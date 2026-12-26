import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as hash;
import 'package:cryptography/cryptography.dart';
import 'package:workday_continuity/relay/relay_api.dart';
import 'package:workday_continuity/relay/relay_crypto.dart';

/// In-memory relay that applies the same rules as relay_server (signature,
/// replay, membership, epoch floor, one entry per key). It exists so the Dart
/// client can be tested without a network; the real server is tested in
/// relay_server/test.
class FakeRelay {
  final Map<String, Uint8List> devices = {};
  final Set<String> nonces = {};
  final Map<String, Set<String>> members = {};
  final Map<String, int> minEpoch = {};
  final Map<String, int> seq = {};
  final Map<String, Map<String, ({int e, int s, Uint8List b})>> entries = {};
  final Map<String, Map<String, Map<int, Uint8List>>> blobs = {};
  DateTime Function() now = DateTime.now;
  int requests = 0;

  /// Entries handed out by pull, to see what a device downloads.
  int served = 0;

  void enroll(String id, List<int> publicKey) =>
      devices[id] = Uint8List.fromList(publicKey);

  RelayHttp get http => (method, uri, headers, body) async {
    requests++;
    final target = uri.hasQuery ? '${uri.path}?${uri.query}' : uri.path;
    RelayResponse err(int s, String c) => RelayResponse(s, {'error': c}, null);
    RelayResponse ok([Map<String, Object?>? j]) =>
        RelayResponse(200, {'ok': true, ...?j}, null);

    final device = headers['X-WC-Device'] ?? '';
    final key = devices[device];
    final time = headers['X-WC-Time'] ?? '';
    final nonce = headers['X-WC-Nonce'] ?? '';
    final sig = b64uDecode(headers['X-WC-Sig']);
    if (key == null ||
        sig == null ||
        (now().millisecondsSinceEpoch - (int.tryParse(time) ?? 0)).abs() >
            120000) {
      return err(401, 'unauthorized');
    }
    final message = utf8.encode(
      'WCR1\n$method\n$target\n$time\n$nonce\n${hash.sha256.convert(body)}',
    );
    final valid = await Ed25519().verify(
      message,
      signature: Signature(
        sig,
        publicKey: SimplePublicKey(key, type: KeyPairType.ed25519),
      ),
    );
    if (!valid || !nonces.add('$device|$nonce'))
      return err(401, 'unauthorized');

    final m = RegExp(
      r'^/v1/ws/([^/]+)(?:/(members|epoch|push|pull|entries|blobs)(?:/([^/]+))?(?:/([^/]+))?)?$',
    ).firstMatch(uri.path);
    if (m == null) return err(404, 'not_found');
    final ws = m.group(1)!;
    final sub = m.group(2);
    final a1 = m.group(3);
    final a2 = m.group(4);
    // Parsed only by the routes that take JSON; blob parts are binary.
    Map<String, Object?> json() => body.isEmpty
        ? <String, Object?>{}
        : jsonDecode(utf8.decode(body)) as Map<String, Object?>;

    if (method == 'PUT' && sub == null) {
      if (!members.containsKey(ws)) {
        members[ws] = {device};
        minEpoch[ws] = 0;
        seq[ws] = 0;
        entries[ws] = {};
        blobs[ws] = {};
      } else if (!members[ws]!.contains(device)) {
        return err(403, 'forbidden');
      }
      return ok();
    }
    if (members[ws]?.contains(device) != true) return err(403, 'forbidden');

    if (sub == 'members' && a1 != null) {
      if (method == 'PUT') {
        if (!devices.containsKey(a1)) return err(404, 'not_found');
        members[ws]!.add(a1);
        return ok();
      }
      if (method == 'DELETE') {
        members[ws]!.remove(a1);
        return ok();
      }
    }
    if (sub == 'epoch') {
      final e = json()['epoch'] as int;
      if (e > minEpoch[ws]!) minEpoch[ws] = e;
      return ok({'minEpoch': minEpoch[ws]});
    }
    if (sub == 'push') {
      final list = json()['entries'] as List;
      for (final raw in list) {
        if ((raw as Map)['e'] as int < minEpoch[ws]!)
          return err(409, 'epoch_stale');
      }
      final seqs = <int>[];
      for (final raw in list) {
        final r = raw as Map;
        final s = seq[ws] = seq[ws]! + 1;
        seqs.add(s);
        entries[ws]![r['k'] as String] = (
          e: r['e'] as int,
          s: s,
          b: b64uDecode(r['b'])!,
        );
      }
      return ok({'seqs': seqs, 'head': seq[ws]});
    }
    if (sub == 'pull') {
      final q = uri.queryParameters;
      final after = int.parse(q['after']!);
      final limit = int.parse(q['limit']!);
      final rows = entries[ws]!.entries.where((e) => e.value.s > after).toList()
        ..sort((x, y) => x.value.s.compareTo(y.value.s));
      final page = rows.take(limit).toList();
      served += page.length;
      return ok({
        'head': seq[ws],
        'more': rows.length > page.length,
        'entries': [
          for (final e in page)
            {
              'k': e.key,
              'e': e.value.e,
              's': e.value.s,
              'b': b64uEncode(e.value.b),
            },
        ],
      });
    }
    if (sub == 'entries' && a1 == 'delete' && method == 'POST') {
      final keys = json()['keys'] as List;
      var deleted = 0;
      for (final k in keys) {
        if (entries[ws]!.remove(k) != null) deleted++;
      }
      return ok({'deleted': deleted});
    }
    if (sub == 'blobs' && a1 != null && a2 == null && method == 'DELETE') {
      blobs[ws]!.remove(a1);
      return ok();
    }
    if (sub == 'blobs' && a1 != null) {
      final parts = blobs[ws]!.putIfAbsent(a1, () => {});
      if (a2 == null && method == 'GET') {
        return blobs[ws]!.containsKey(a1) && parts.isNotEmpty
            ? ok({'parts': parts.length})
            : err(404, 'not_found');
      }
      if (a2 != null && method == 'PUT') {
        parts[int.parse(a2)] = Uint8List.fromList(body);
        return ok();
      }
      if (a2 != null && method == 'GET') {
        final p = parts[int.parse(a2)];
        return p == null ? err(404, 'not_found') : RelayResponse(200, null, p);
      }
    }
    return err(404, 'not_found');
  };
}

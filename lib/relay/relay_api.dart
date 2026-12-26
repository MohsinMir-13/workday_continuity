import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as hash;
import 'package:cryptography/cryptography.dart';

import '../security/pairing_service.dart';
import 'relay_crypto.dart';
import '../brand.dart';

/// An error answer from the relay (or a refusal to talk to it).
class RelayException implements Exception {
  const RelayException(this.status, this.code, [this.message]);
  final int status;
  final String code;
  final String? message;

  bool get isEpochStale => status == 409 && code == 'epoch_stale';
  bool get isForbidden => status == 403;
  bool get isNotFound => status == 404;
  bool get isQuota => status == 413 && code == 'quota';

  @override
  String toString() =>
      message ??
      switch (code) {
        'epoch_stale' =>
          'Another device rotated the workspace key. Sync directly with a current member first.',
        'quota' => 'The relay storage for this workspace is full.',
        'rate_limited' => 'The relay is busy. Try again in a minute.',
        'forbidden' =>
          'The relay does not recognise this device as a member of the workspace.',
        'unauthorized' =>
          'The relay does not accept this device. Enrol it again.',
        'network' => 'The relay could not be reached.',
        _ => 'The relay refused the request ($code).',
      };
}

class RelayResponse {
  const RelayResponse(this.status, this.json, this.bytes);
  final int status;
  final Map<String, Object?>? json;
  final Uint8List? bytes;
}

typedef RelayHttp =
    Future<RelayResponse> Function(
      String method,
      Uri uri,
      Map<String, String> headers,
      List<int> body,
    );

const int _maxJsonResponse = 6 * 1024 * 1024;
const int _maxBlobResponse = 1024 * 1024 + 512;

/// Signed HTTP client for the relay protocol (WCR1). Every request is signed
/// with the device's Ed25519 identity over method, target, time, a one-time
/// nonce and the body hash, so it cannot be altered or replayed.
class RelayApi {
  RelayApi({
    required this.baseUrl,
    required this.identity,
    RelayHttp? http,
    DateTime Function()? now,
    Random? random,
  }) : _http = http ?? _defaultHttp,
       _now = now ?? DateTime.now,
       _random = random ?? Random.secure() {
    final uri = Uri.tryParse(baseUrl);
    if (uri == null || !uri.hasAuthority || uri.host.isEmpty) {
      throw const RelayException(
        0,
        'bad_url',
        'Enter the relay address, for example https://relay.example.com',
      );
    }
    final loopback =
        uri.host == 'localhost' ||
        uri.host == '127.0.0.1' ||
        uri.host == '::1' ||
        uri.host == '[::1]';
    if (uri.scheme != 'https' && !(uri.scheme == 'http' && loopback)) {
      throw const RelayException(
        0,
        'insecure_url',
        'The relay address must start with https:// (plain http is only allowed for this computer).',
      );
    }
    if ((uri.path.isNotEmpty && uri.path != '/') ||
        uri.hasQuery ||
        uri.userInfo.isNotEmpty) {
      throw const RelayException(
        0,
        'bad_url',
        'Use the relay address without a path, for example https://relay.example.com',
      );
    }
  }

  final String baseUrl;
  final LocalDeviceIdentity identity;
  final RelayHttp _http;
  final DateTime Function() _now;
  final Random _random;

  Uri _uri(String target) {
    final base = Uri.parse(baseUrl);
    return Uri.parse('${base.scheme}://${base.authority}$target');
  }

  Future<RelayResponse> request(
    String method,
    String target, {
    Object? json,
    List<int>? bytes,
    String? deviceIdOverride,
  }) async {
    final body =
        bytes ?? (json == null ? const <int>[] : utf8.encode(jsonEncode(json)));
    final time = '${_now().millisecondsSinceEpoch}';
    final nonce = b64uEncode(
      List<int>.generate(16, (_) => _random.nextInt(256)),
    );
    final message = utf8.encode(
      'WCR1\n$method\n$target\n$time\n$nonce\n${hash.sha256.convert(body)}',
    );
    final signature = await Ed25519().sign(
      message,
      keyPair: identity.signingKeyPair,
    );
    final headers = <String, String>{
      'X-WC-Device': deviceIdOverride ?? identity.deviceId,
      'X-WC-Time': time,
      'X-WC-Nonce': nonce,
      'X-WC-Sig': b64uEncode(signature.bytes),
      if (body.isNotEmpty)
        'Content-Type': bytes != null
            ? 'application/octet-stream'
            : 'application/json',
    };
    final RelayResponse response;
    try {
      response = await _http(method, _uri(target), headers, body);
    } on RelayException {
      rethrow;
    } on TimeoutException {
      throw const RelayException(0, 'network');
    } on SocketException {
      throw const RelayException(0, 'network');
    } on HandshakeException {
      throw const RelayException(
        0,
        'tls',
        'The relay certificate was not accepted. Check the address and the server certificate.',
      );
    } on HttpException {
      throw const RelayException(0, 'network');
    }
    if (response.status < 200 || response.status >= 300) {
      final code = response.json?['error'];
      throw RelayException(
        response.status,
        code is String ? code : 'http_${response.status}',
      );
    }
    return response;
  }

  Map<String, Object?> _json(RelayResponse r) =>
      r.json ??
      (throw const RelayException(
        0,
        'bad_reply',
        'Unexpected reply from the relay.',
      ));

  // ---- protocol calls ------------------------------------------------------

  Future<void> enroll(String token, String name) async {
    await request(
      'POST',
      '/v1/enroll',
      json: {
        'token': token.trim(),
        'deviceId': identity.deviceId,
        'publicKey': b64uEncode(identity.signingPublicKey.bytes),
        'name': name,
      },
    );
  }

  Future<void> health() async {
    final r = await _http('GET', _uri('/v1/health'), const {}, const []);
    if (r.status != 200 || r.json?['ok'] != true)
      throw const RelayException(
        0,
        'not_a_relay',
        'That address does not look like a $kAppName relay.',
      );
  }

  /// Creates the workspace on the relay, or confirms we are already a member.
  Future<void> ensureWorkspace(String ws) =>
      request('PUT', '/v1/ws/$ws', json: const {});

  Future<Map<String, Object?>> info(String ws) async =>
      _json(await request('GET', '/v1/ws/$ws'));

  Future<void> addMember(String ws, String deviceId) =>
      request('PUT', '/v1/ws/$ws/members/$deviceId', json: const {});

  Future<void> removeMember(String ws, String deviceId) =>
      request('DELETE', '/v1/ws/$ws/members/$deviceId');

  Future<void> raiseEpoch(String ws, int epoch) =>
      request('POST', '/v1/ws/$ws/epoch', json: {'epoch': epoch});

  Future<Map<String, Object?>> push(
    String ws,
    List<({String k, int e, List<int> b})> entries,
  ) async {
    final r = await request(
      'POST',
      '/v1/ws/$ws/push',
      json: {
        'entries': [
          for (final e in entries) {'k': e.k, 'e': e.e, 'b': b64uEncode(e.b)},
        ],
      },
    );
    return _json(r);
  }

  /// Removes entries by key; unknown keys are ignored. At most 200 per call.
  Future<int> deleteEntries(String ws, List<String> keys) async {
    final r = _json(
      await request('POST', '/v1/ws/$ws/entries/delete', json: {'keys': keys}),
    );
    return r['deleted'] is int ? r['deleted'] as int : 0;
  }

  Future<void> deleteBlob(String ws, String blobId) =>
      request('DELETE', '/v1/ws/$ws/blobs/$blobId');

  Future<Map<String, Object?>> pull(
    String ws,
    int after, {
    int limit = 100,
  }) async =>
      _json(await request('GET', '/v1/ws/$ws/pull?after=$after&limit=$limit'));

  Future<void> putBlobPart(
    String ws,
    String blobId,
    int part,
    List<int> data,
  ) => request('PUT', '/v1/ws/$ws/blobs/$blobId/$part', bytes: data);

  Future<Uint8List> getBlobPart(String ws, String blobId, int part) async {
    final r = await request('GET', '/v1/ws/$ws/blobs/$blobId/$part');
    return r.bytes ?? (throw const RelayException(0, 'bad_reply'));
  }

  Future<Map<String, Object?>?> blobInfo(String ws, String blobId) async {
    try {
      return _json(await request('GET', '/v1/ws/$ws/blobs/$blobId'));
    } on RelayException catch (e) {
      if (e.isNotFound) return null;
      rethrow;
    }
  }
}

/// Production transport: dart:io with strict timeouts and response caps.
/// Certificates are validated by the platform; there is no override.
Future<RelayResponse> _defaultHttp(
  String method,
  Uri uri,
  Map<String, String> headers,
  List<int> body,
) async {
  final client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 10)
    ..idleTimeout = const Duration(seconds: 5)
    ..autoUncompress = false;
  try {
    final request = await client
        .openUrl(method, uri)
        .timeout(const Duration(seconds: 15));
    request.followRedirects = false;
    headers.forEach(request.headers.set);
    if (body.isNotEmpty) {
      request.contentLength = body.length;
      request.add(body);
    }
    final response = await request.close().timeout(const Duration(seconds: 60));
    final isJson =
        (response.headers.contentType?.mimeType ?? '') == 'application/json';
    final cap = isJson ? _maxJsonResponse : _maxBlobResponse;
    final builder = BytesBuilder(copy: false);
    await for (final chunk in response.timeout(const Duration(seconds: 60))) {
      builder.add(chunk);
      if (builder.length > cap) {
        throw const RelayException(
          0,
          'too_large',
          'The relay sent an oversized reply.',
        );
      }
    }
    final data = builder.takeBytes();
    if (isJson) {
      Map<String, Object?>? json;
      try {
        final decoded = jsonDecode(utf8.decode(data));
        if (decoded is Map) json = Map<String, Object?>.from(decoded);
      } on FormatException {
        json = null;
      }
      return RelayResponse(response.statusCode, json, null);
    }
    return RelayResponse(response.statusCode, null, data);
  } finally {
    client.close(force: true);
  }
}

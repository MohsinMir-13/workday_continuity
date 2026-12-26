import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:workday_continuity/data/content_repository.dart';
import 'package:workday_continuity/domain/content_item.dart';
import 'package:workday_continuity/relay/relay_api.dart';
import 'package:workday_continuity/relay/relay_crypto.dart';
import 'package:workday_continuity/relay/relay_key_store.dart';
import 'package:workday_continuity/relay/relay_sync.dart';
import 'package:workday_continuity/security/pairing_service.dart';
import 'package:workday_continuity/sync/sync_protocol.dart';

import '../support/test_db.dart';
import 'fake_relay.dart';

const ws = 'ws-relay-shared';

class Node {
  Node(this.identity, this.device, this.relay)
    : keys = RelayKeyStore(device.database);
  final LocalDeviceIdentity identity;
  final TestDevice device;
  final FakeRelay relay;
  final RelayKeyStore keys;

  ContentRepository get repo => device.repo;
  String get id => identity.deviceId;

  RelaySync sync() => RelaySync(
    repo: repo,
    keys: keys,
    api: RelayApi(
      baseUrl: 'https://relay.test',
      identity: identity,
      http: relay.http,
    ),
    selfDeviceId: id,
  );

  static Future<Node> create(
    FakeRelay relay,
    int seed, {
    bool enroll = true,
  }) async {
    final identity = await LocalDeviceIdentity.generateForTest('n$seed');
    final device = await TestDevice.create(identity.deviceId, seed: seed);
    if (enroll)
      relay.enroll(identity.deviceId, identity.signingPublicKey.bytes);
    return Node(identity, device, relay);
  }
}

void main() {
  late FakeRelay relay;
  late Node a;
  late Node b;

  setUp(() async {
    relay = FakeRelay();
    a = await Node.create(relay, 1);
    b = await Node.create(relay, 2);
    a.device.trust(b.device, ws);
    b.device.trust(a.device, ws);
    a.keys.enable(ws);
    b.keys.save(a.keys.load(ws)!); // what a direct sync does
  });
  tearDown(() async {
    await a.device.dispose();
    await b.device.dispose();
  });

  Set<String> titles(Node n) =>
      n.repo.query(ItemQuery(workspaceId: ws)).map((i) => i.title).toSet();

  test('items travel both ways and a second run transfers nothing', () async {
    a.repo.create(workspaceId: ws, kind: ContentKind.task, title: 'from A');
    final first = await a.sync().sync(ws);
    expect(first.pushed, 1);
    await b.sync().sync(ws);
    b.repo.create(workspaceId: ws, kind: ContentKind.note, title: 'from B');
    await b.sync().sync(ws);
    await a.sync().sync(ws);
    expect(titles(a), {'from A', 'from B'});
    expect(titles(b), titles(a));
    final quiet = await a.sync().sync(ws);
    expect(quiet.pushed, 0);
    expect(quiet.pulled, 0);
  });

  test('a device does not download its own pushes again', () async {
    for (var i = 0; i < 3; i++) {
      a.repo.create(workspaceId: ws, kind: ContentKind.note, title: 'n$i');
    }
    await a.sync().sync(ws);
    relay.served = 0;
    await a.sync().sync(ws);
    expect(relay.served, 0, reason: 'nothing new on the relay but our own');

    // When another device pushed in between, its entries still arrive.
    await b.sync().sync(ws);
    b.repo.create(workspaceId: ws, kind: ContentKind.task, title: 'from B');
    await b.sync().sync(ws);
    a.repo.create(workspaceId: ws, kind: ContentKind.task, title: 'from A');
    relay.served = 0;
    await a.sync().sync(ws);
    expect(titles(a), contains('from B'));
    expect(relay.served, greaterThan(0));
  });

  test('entries under a losing index key are removed from the relay', () async {
    // Two devices turn the relay on separately, so each has its own keys.
    final c = await Node.create(relay, 3);
    addTearDown(c.device.dispose);
    a.device.trust(c.device, ws);
    c.device.trust(a.device, ws);
    c.keys.enable(ws);
    a.repo.create(workspaceId: ws, kind: ContentKind.note, title: 'from A');
    c.repo.create(workspaceId: ws, kind: ContentKind.note, title: 'from C');
    await a.sync().sync(ws);
    await c.sync().sync(ws); // c is a member only once a added it
    expect(relay.entries[ws]!.length, greaterThanOrEqualTo(2));

    // A direct sync exchanges items and key sets; both pick the same winner.
    final aKeys = a.keys.load(ws)!;
    final cKeys = c.keys.load(ws)!;
    a.keys.merge(ws, cKeys);
    c.keys.merge(ws, aKeys);
    for (final item in a.repo.query(ItemQuery(workspaceId: ws))) {
      c.repo.applyRemote(item);
    }
    for (final item in c.repo.query(ItemQuery(workspaceId: ws))) {
      a.repo.applyRemote(item);
    }
    final winner = a.keys.load(ws)!;
    expect(winner.sameAs(c.keys.load(ws)!), isTrue);

    await a.sync().sync(ws);
    await c.sync().sync(ws);
    final expected = {
      for (final item in a.repo.query(ItemQuery(workspaceId: ws)))
        await winner.itemKey(item.id),
    };
    expect(relay.entries[ws]!.keys.toSet(), expected, reason: 'no leftovers');
    expect(a.keys.staleIndexKeys(ws), isEmpty);
    expect(c.keys.staleIndexKeys(ws), isEmpty);
  });

  test('the relay stores nothing readable', () async {
    a.repo.create(
      workspaceId: ws,
      kind: ContentKind.task,
      title: 'TOP-SECRET-TITLE',
    );
    await a.sync().sync(ws);
    for (final entry in relay.entries[ws]!.values) {
      expect(
        utf8.decode(entry.b, allowMalformed: true).contains('TOP-SECRET'),
        isFalse,
      );
    }
    expect(relay.entries[ws]!.keys.every((k) => k.length == 43), isTrue);
  });

  test(
    'concurrent edits of one item converge through the relay and keep both versions',
    () async {
      final item = a.repo.create(
        workspaceId: ws,
        kind: ContentKind.task,
        title: 'shared',
      );
      await a.sync().sync(ws);
      await b.sync().sync(ws);
      a.repo.update(item.id, {'title': 'A title'});
      b.repo.update(item.id, {'title': 'B title', 'body': 'only B'});
      for (var i = 0; i < 3; i++) {
        await a.sync().sync(ws);
        await b.sync().sync(ws);
      }
      final x = a.repo.get(item.id)!;
      final y = b.repo.get(item.id)!;
      expect(x.digest, y.digest);
      expect(x.body, 'only B');
      expect(
        a.repo.conflicts(workspaceId: ws).length +
            b.repo.conflicts(workspaceId: ws).length,
        greaterThan(0),
      );
    },
  );

  test('a stale overwrite on the relay is repaired by the next sync', () async {
    final item = a.repo.create(
      workspaceId: ws,
      kind: ContentKind.task,
      title: 'v1',
    );
    await a.sync().sync(ws);
    await b.sync().sync(ws);
    b.repo.update(item.id, {'body': 'newer from B'});
    await b.sync().sync(ws);
    // A, still on the old state, edits another field and uploads over B's entry.
    a.repo.update(item.id, {'title': 'v2'});
    await a.sync().sync(ws);
    await b.sync().sync(ws);
    await a.sync().sync(ws);
    expect(a.repo.get(item.id)!.digest, b.repo.get(item.id)!.digest);
    expect(a.repo.get(item.id)!.body, 'newer from B');
    expect(a.repo.get(item.id)!.title, 'v2');
  });

  test(
    'a device that is not a member is turned away and cannot read',
    () async {
      final c = await Node.create(relay, 3);
      addTearDown(c.device.dispose);
      c.device.trust(a.device, ws);
      c.keys.save(a.keys.load(ws)!);
      a.repo.create(workspaceId: ws, kind: ContentKind.task, title: 'x');
      await a.sync().sync(ws);
      await expectLater(c.sync().sync(ws), throwsA(isA<RelayNotMember>()));
      // After A learns about C and syncs, C is added.
      a.device.trust(c.device, ws);
      final result = await a.sync().sync(ws);
      expect(result.peersNotEnrolled, 0);
      await c.sync().sync(ws);
      expect(titles(c), {'x'});
    },
  );

  test('members that have not enrolled are reported, not fatal', () async {
    final stranger = await Node.create(relay, 4, enroll: false);
    addTearDown(stranger.device.dispose);
    a.device.trust(stranger.device, ws);
    final result = await a.sync().sync(ws);
    expect(result.peersNotEnrolled, 1);
  });

  test(
    'revoking a device rotates the key, removes it and locks it out',
    () async {
      a.repo.create(workspaceId: ws, kind: ContentKind.task, title: 'before');
      await a.sync().sync(ws);
      await b.sync().sync(ws);

      a.keys.onDeviceRevoked(b.id, [ws]);
      a.repo.removeMember(ws, b.id);
      expect(a.keys.load(ws)!.currentEpoch, 1);
      await a.sync().sync(ws);

      expect(relay.members[ws], {a.id});
      expect(relay.minEpoch[ws], 1);
      b.repo.create(
        workspaceId: ws,
        kind: ContentKind.task,
        title: 'after revoke',
      );
      await expectLater(b.sync().sync(ws), throwsA(isA<RelayNotMember>()));
    },
  );

  test(
    'a member on an old key epoch is refused with epoch_stale until it gets the new key',
    () async {
      final c = await Node.create(relay, 5);
      addTearDown(c.device.dispose);
      a.device.trust(c.device, ws);
      c.device.trust(a.device, ws);
      c.keys.save(a.keys.load(ws)!);
      await a.sync().sync(ws);
      await c.sync().sync(ws);

      // A revokes B; C has not heard about the new key yet.
      a.keys.onDeviceRevoked(b.id, [ws]);
      a.repo.removeMember(ws, b.id);
      await a.sync().sync(ws);
      c.repo.create(workspaceId: ws, kind: ContentKind.task, title: 'late');
      await expectLater(
        c.sync().sync(ws),
        throwsA(
          isA<RelayException>().having(
            (e) => e.isEpochStale,
            'epoch stale',
            isTrue,
          ),
        ),
      );
      // C receives the key directly from A, then everything works again.
      c.keys.merge(ws, a.keys.load(ws)!);
      await c.sync().sync(ws);
      await a.sync().sync(ws);
      expect(titles(a), contains('late'));
    },
  );

  test(
    'entries written with an unknown epoch are counted and retried, not skipped past',
    () async {
      a.repo.create(workspaceId: ws, kind: ContentKind.task, title: 'old key');
      await a.sync().sync(ws);
      final newer = a.keys.load(ws)!;
      newer.rotate();
      a.keys.save(newer);
      a.repo.create(workspaceId: ws, kind: ContentKind.task, title: 'new key');
      await a.sync().sync(ws);

      final result = await b.sync().sync(ws); // B only has epoch 0
      expect(result.needKeys, 1);
      expect(titles(b), {'old key'});
      b.keys.merge(ws, a.keys.load(ws)!);
      final again = await b.sync().sync(ws);
      expect(again.needKeys, 0);
      expect(titles(b), {'old key', 'new key'});
    },
  );

  test('tampered and relocated entries are ignored', () async {
    a.repo.create(workspaceId: ws, kind: ContentKind.task, title: 'one');
    a.repo.create(workspaceId: ws, kind: ContentKind.task, title: 'two');
    await a.sync().sync(ws);
    final keysList = relay.entries[ws]!.keys.toList();
    final first = relay.entries[ws]![keysList[0]]!;
    final second = relay.entries[ws]![keysList[1]]!;
    // Flip a byte in the first, and move the second under the first's key.
    final flipped = Uint8List.fromList(first.b)..[40] ^= 1;
    relay.entries[ws]![keysList[0]] = (e: first.e, s: first.s, b: flipped);
    relay.entries[ws]![keysList[1]] = (
      e: second.e,
      s: second.s,
      b: Uint8List.fromList(first.b),
    );
    final result = await b.sync().sync(ws);
    expect(result.pulled, 0);
    expect(result.skipped, 2);
    expect(titles(b), isEmpty);
  });

  test('attachments are uploaded in parts and verified on download', () async {
    final bytes = Uint8List.fromList(
      List.generate(2500000, (i) => (i * 7) % 251),
    );
    final meta = a.repo.addAttachment(
      workspaceId: ws,
      name: 'plan.pdf',
      mime: 'application/pdf',
      bytes: bytes,
    );
    a.repo.create(
      workspaceId: ws,
      kind: ContentKind.document,
      title: 'doc',
      attachmentIds: [meta.id],
    );
    final up = await a.sync().sync(ws);
    expect(up.blobsUploaded, 1);
    final down = await b.sync().sync(ws);
    expect(down.blobsDownloaded, 1);
    expect(b.repo.attachmentBytes(meta.id), bytes);
    expect((await b.sync().sync(ws)).blobsDownloaded, 0);
  });

  test('a corrupted attachment part is rejected', () async {
    final meta = a.repo.addAttachment(
      workspaceId: ws,
      name: 'n.txt',
      mime: 'text/plain',
      bytes: utf8.encode('hello relay'),
    );
    a.repo.create(
      workspaceId: ws,
      kind: ContentKind.document,
      title: 'doc',
      attachmentIds: [meta.id],
    );
    await a.sync().sync(ws);
    final store = relay.blobs[ws]!.values.single;
    store[1] = Uint8List.fromList(store[1]!)..[20] ^= 1;
    await b.sync().sync(ws);
    expect(b.repo.attachmentMeta(meta.id), isNull);
  });

  test('without keys nothing is sent', () async {
    final c = await Node.create(relay, 6);
    addTearDown(c.device.dispose);
    c.device.trust(a.device, ws);
    await expectLater(c.sync().sync(ws), throwsA(isA<RelayNeedsKeys>()));
    expect(relay.requests, 0);
  });

  test('replayed requests are refused by the relay', () async {
    final api = RelayApi(
      baseUrl: 'https://relay.test',
      identity: a.identity,
      http: relay.http,
    );
    Map<String, String>? captured;
    final spy = RelayApi(
      baseUrl: 'https://relay.test',
      identity: a.identity,
      http: (m, u, h, body) {
        captured = h;
        return relay.http(m, u, h, body);
      },
    );
    await spy.ensureWorkspace(ws);
    await expectLater(
      relay.http(
        'PUT',
        Uri.parse('https://relay.test/v1/ws/$ws'),
        captured!,
        utf8.encode('{}'),
      ),
      completion(isA<RelayResponse>().having((r) => r.status, 'status', 401)),
    );
    expect(api.baseUrl, startsWith('https://'));
  });

  test('insecure or malformed relay addresses are refused', () async {
    for (final url in [
      'http://relay.example.com',
      'ftp://x',
      'https://relay.example.com/path',
      'https://u:p@relay.example.com',
      'relay',
    ]) {
      expect(
        () => RelayApi(baseUrl: url, identity: a.identity),
        throwsA(isA<RelayException>()),
        reason: url,
      );
    }
    expect(
      () => RelayApi(baseUrl: 'http://127.0.0.1:8787', identity: a.identity),
      returnsNormally,
    );
  });

  test(
    'direct sync hands the key set to a member and never to a stranger',
    () async {
      final c = await Node.create(relay, 7);
      addTearDown(c.device.dispose);
      // A (responder) trusts B and C only for ws via different workspaces.
      final responder = SyncResponder(
        repo: a.repo,
        peerDeviceId: b.id,
        relayKeys: a.keys,
      );
      final reply = await responder.handle({
        't': 'wskeys',
        'ws': ws,
        'keys': null,
      });
      expect(reply['ok'], isTrue);
      expect(
        WorkspaceKeys.fromJson(ws, reply['keys']).sameAs(a.keys.load(ws)!),
        isTrue,
      );

      final stranger = SyncResponder(
        repo: a.repo,
        peerDeviceId: c.id,
        relayKeys: a.keys,
      );
      final refused = await stranger.handle({
        't': 'wskeys',
        'ws': ws,
        'keys': null,
      });
      expect(refused['ok'], isFalse);
      expect(refused.containsKey('keys'), isFalse);
    },
  );

  test('a full direct sync carries keys to a device that had none', () async {
    final fresh = await Node.create(relay, 8);
    addTearDown(fresh.device.dispose);
    a.device.trust(fresh.device, ws);
    fresh.device.trust(a.device, ws);
    final responder = SyncResponder(
      repo: a.repo,
      peerDeviceId: fresh.id,
      relayKeys: a.keys,
    );
    await SyncInitiator(
      repo: fresh.repo,
      peerDeviceId: a.id,
      relayKeys: fresh.keys,
      send: (r) async =>
          jsonDecode(
                jsonEncode(
                  await responder.handle(
                    jsonDecode(jsonEncode(r)) as Map<String, Object?>,
                  ),
                ),
              )
              as Map<String, Object?>,
    ).run(ws);
    expect(fresh.keys.load(ws)!.sameAs(a.keys.load(ws)!), isTrue);
  });
}

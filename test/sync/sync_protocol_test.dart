import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:workday_continuity/data/content_repository.dart';
import 'package:workday_continuity/domain/content_item.dart';
import 'package:workday_continuity/sync/sync_protocol.dart';

import '../support/test_db.dart';

const ws = 'ws-shared';

void main() {
  late TestDevice a;
  late TestDevice b;

  setUp(() async {
    a = await TestDevice.create('dev-a', seed: 1);
    b = await TestDevice.create('dev-b', seed: 2);
    a.trust(b, ws);
    b.trust(a, ws);
  });
  tearDown(() async {
    await a.dispose();
    await b.dispose();
  });

  /// Runs a full sync with [from] as initiator against [to] as responder,
  /// passing every message through JSON like the real transport does.
  Future<dynamic> sync(TestDevice from, TestDevice to) {
    final responder = SyncResponder(repo: to.repo, peerDeviceId: from.id);
    final initiator = SyncInitiator(
      repo: from.repo,
      peerDeviceId: to.id,
      send: (request) async {
        final wire = jsonDecode(jsonEncode(request)) as Map<String, Object?>;
        final reply = await responder.handle(wire);
        return jsonDecode(jsonEncode(reply)) as Map<String, Object?>;
      },
    );
    return initiator.run(ws);
  }

  test('items created on each side end up on both', () async {
    a.repo.create(workspaceId: ws, kind: ContentKind.task, title: 'from A');
    b.repo.create(workspaceId: ws, kind: ContentKind.note, title: 'from B');
    await sync(a, b);
    final titlesA = a.repo
        .query(ItemQuery(workspaceId: ws))
        .map((i) => i.title)
        .toSet();
    final titlesB = b.repo
        .query(ItemQuery(workspaceId: ws))
        .map((i) => i.title)
        .toSet();
    expect(titlesA, {'from A', 'from B'});
    expect(titlesB, titlesA);
  });

  test('a second sync with no changes transfers nothing', () async {
    a.repo.create(workspaceId: ws, kind: ContentKind.task, title: 'one');
    await sync(a, b);
    final summary = await sync(a, b);
    expect(summary.sent, 0);
    expect(summary.received, 0);
  });

  test(
    'edits made on both sides while apart merge, and text clashes keep both versions',
    () async {
      final item = a.repo.create(
        workspaceId: ws,
        kind: ContentKind.task,
        title: 'Call supplier',
      );
      await sync(a, b);

      a.repo.update(item.id, {'title': 'Call Acme'});
      b.repo.update(item.id, {'title': 'Call Globex', 'priority': 'high'});
      a.repo.update(item.id, {'state': 'done'});

      await sync(a, b);
      await sync(b, a);

      final onA = a.repo.get(item.id)!;
      final onB = b.repo.get(item.id)!;
      expect(onA.digest, onB.digest);
      expect(onA.title, onB.title);
      expect(onA.priority, Priority.high);
      expect(onA.state, TaskState.done);

      final conflicts = [
        ...a.repo.conflicts(workspaceId: ws),
        ...b.repo.conflicts(workspaceId: ws),
      ];
      expect(
        conflicts,
        isNotEmpty,
        reason: 'the losing title must be kept for the user',
      );
      expect(conflicts.map((c) => c.field).toSet(), {'title'});
      final losing = {
        'Call Acme',
        'Call Globex',
      }.difference({onA.title}).single;
      expect(conflicts.any((c) => c.discarded == losing), isTrue);
    },
  );

  test('a deletion on one device propagates and is not resurrected', () async {
    final item = a.repo.create(
      workspaceId: ws,
      kind: ContentKind.note,
      title: 'gone soon',
    );
    await sync(a, b);
    b.repo.softDelete(item.id);
    await sync(a, b);
    await sync(b, a);
    expect(a.repo.query(ItemQuery(workspaceId: ws)), isEmpty);
    expect(a.repo.get(item.id)!.deleted, isTrue);
  });

  test('attachments travel in chunks and arrive intact', () async {
    final bytes = List<int>.generate(300 * 1024, (i) => (i * 31) % 256);
    final meta = a.repo.addAttachment(
      workspaceId: ws,
      name: 'plan.pdf',
      mime: 'application/pdf',
      bytes: bytes,
    );
    a.repo.create(
      workspaceId: ws,
      kind: ContentKind.document,
      title: 'Plan',
      attachmentIds: [meta.id],
    );
    final summary = await sync(b, a); // B pulls from A
    expect(summary.attachmentsReceived, 1);
    expect(b.repo.attachmentBytes(meta.id), bytes);
  });

  test('a revoked device is refused', () async {
    a.repo.create(workspaceId: ws, kind: ContentKind.note, title: 'private');
    a.database.revokeDevice(b.id);
    await expectLater(sync(b, a), throwsA(isA<SyncProtocolException>()));
    expect(b.repo.query(ItemQuery(workspaceId: ws)), isEmpty);
  });

  test('a device that is not a member of the workspace is refused', () async {
    a.repo.removeMember(ws, b.id);
    await expectLater(sync(b, a), throwsA(isA<SyncProtocolException>()));
  });

  test(
    'the responder rejects unknown message types and malformed pushes',
    () async {
      final responder = SyncResponder(repo: a.repo, peerDeviceId: b.id);
      expect((await responder.handle({'t': 'format_disk'}))['ok'], isFalse);
      expect(
        (await responder.handle({
          't': 'push',
          'ws': ws,
          'items': 'nope',
        }))['ok'],
        isFalse,
      );
      final malformed = await responder.handle({
        't': 'push',
        'ws': ws,
        'items': [
          {'id': '../x', 'ws': ws},
        ],
      });
      expect(malformed['rejected'], 1);
      expect(a.repo.query(ItemQuery(workspaceId: ws)), isEmpty);
      expect(
        (await responder.handle({
          't': 'manifest',
          'ws': 'some-other-workspace',
        }))['ok'],
        isFalse,
      );
    },
  );
}

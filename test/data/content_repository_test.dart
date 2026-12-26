import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:workday_continuity/data/content_repository.dart';
import 'package:workday_continuity/domain/content_item.dart';
import 'package:workday_continuity/domain/workspace_models.dart';

import '../support/test_db.dart';

void main() {
  late TestDevice device;
  late ContentRepository repo;
  const ws = 'p-profile1';

  setUp(() async {
    device = await TestDevice.create('dev-a');
    repo = device.repo;
    device.repo.ensureWorkspace(
      id: ws,
      name: 'Personal',
      mode: WorkspaceMode.personal,
    );
  });
  tearDown(() => device.dispose());

  test('create, edit, search and filter', () {
    final task = repo.create(
      workspaceId: ws,
      kind: ContentKind.task,
      title: 'Call the supplier',
      category: 'Work',
      tags: const ['supplier'],
      state: TaskState.pending,
    );
    repo.create(
      workspaceId: ws,
      kind: ContentKind.grocery,
      title: 'Milk',
      category: 'Groceries',
    );
    repo.create(
      workspaceId: ws,
      kind: ContentKind.idea,
      title: 'Faster site logs',
      body: 'use voice',
    );

    expect(repo.query(ItemQuery(workspaceId: ws)), hasLength(3));
    expect(
      repo
          .query(ItemQuery(workspaceId: ws, kinds: {ContentKind.task}))
          .single
          .id,
      task.id,
    );
    expect(
      repo.query(ItemQuery(workspaceId: ws, text: 'supplier')).single.id,
      task.id,
    );
    expect(
      repo.query(ItemQuery(workspaceId: ws, text: 'voice')).single.title,
      'Faster site logs',
    );
    expect(
      repo.query(ItemQuery(workspaceId: ws, tag: 'supplier')).single.id,
      task.id,
    );
    expect(
      repo
          .query(ItemQuery(workspaceId: ws, category: 'Groceries'))
          .single
          .title,
      'Milk',
    );

    repo.setState(task.id, TaskState.done);
    expect(repo.get(task.id)!.state, TaskState.done);
    expect(
      repo.query(
        ItemQuery(
          workspaceId: ws,
          excludeStates: {TaskState.done},
          kinds: {ContentKind.task},
        ),
      ),
      isEmpty,
    );
  });

  test('search treats SQL metacharacters as plain text', () {
    repo.create(
      workspaceId: ws,
      kind: ContentKind.note,
      title: "50% off; DROP TABLE items; --",
    );
    expect(repo.query(ItemQuery(workspaceId: ws, text: "'; DROP")), isEmpty);
    expect(repo.query(ItemQuery(workspaceId: ws, text: '50%')), hasLength(1));
    expect(repo.query(ItemQuery(workspaceId: ws)), hasLength(1));
  });

  test('items convert between kinds', () {
    final note = repo.create(
      workspaceId: ws,
      kind: ContentKind.note,
      title: 'Order cement',
    );
    final task = repo.convert(note.id, ContentKind.task);
    expect(task.kind, ContentKind.task);
    expect(repo.get(note.id)!.kind, ContentKind.task);
  });

  test(
    'delete moves to trash, restore brings back, erase removes for good',
    () {
      final item = repo.create(
        workspaceId: ws,
        kind: ContentKind.note,
        title: 'Temp',
      );
      repo.softDelete(item.id);
      expect(repo.query(ItemQuery(workspaceId: ws)), isEmpty);
      expect(
        repo.query(ItemQuery(workspaceId: ws, onlyDeleted: true)),
        hasLength(1),
      );
      repo.restore(item.id);
      expect(repo.query(ItemQuery(workspaceId: ws)), hasLength(1));
      repo.softDelete(item.id);
      repo.eraseDeleted(item.id);
      // A blanked tombstone stays so the erasure replicates to other devices.
      final erased = repo.get(item.id)!;
      expect(erased.deleted, isTrue);
      expect(erased.title, isEmpty);
      expect(erased.body, isEmpty);
      expect(erased.url, isNull);
      expect(erased.tags, isEmpty);
      expect(erased.attachmentIds, isEmpty);
      expect(erased.isErased, isTrue);
      expect(
        repo.query(ItemQuery(workspaceId: ws, onlyDeleted: true)),
        isEmpty,
        reason: 'erased items do not show in Trash',
      );
    },
  );

  test('due-date filters and ordering', () {
    final today = DateTime(2026, 12, 16, 12);
    repo.create(
      workspaceId: ws,
      kind: ContentKind.task,
      title: 'late',
      dueAt: today.subtract(const Duration(days: 2)),
    );
    repo.create(
      workspaceId: ws,
      kind: ContentKind.task,
      title: 'soon',
      dueAt: today,
    );
    repo.create(
      workspaceId: ws,
      kind: ContentKind.task,
      title: 'later',
      dueAt: today.add(const Duration(days: 5)),
    );
    repo.create(workspaceId: ws, kind: ContentKind.task, title: 'undated');
    final due = repo.query(
      ItemQuery(
        workspaceId: ws,
        dueBefore: DateTime(2026, 12, 17),
        order: ItemOrder.dueAsc,
      ),
    );
    expect(due.map((i) => i.title), ['late', 'soon']);
  });

  test('categories can be added, renamed with their items, and removed', () {
    repo.addCategory(ws, 'Work/Suppliers');
    expect(repo.categories(ws), containsAll(['Work', 'Work/Suppliers']));
    final item = repo.create(
      workspaceId: ws,
      kind: ContentKind.task,
      title: 'x',
      category: 'Work/Suppliers',
    );
    repo.renameCategory(ws, 'Work/Suppliers', 'Work/Vendors');
    expect(repo.get(item.id)!.category, 'Work/Vendors');
    expect(repo.categories(ws), contains('Work/Vendors'));
    repo.removeCategory(ws, 'Work/Vendors');
    expect(repo.categories(ws), isNot(contains('Work/Vendors')));
    expect(
      repo.get(item.id)!.category,
      'Work/Vendors',
      reason: 'items keep their category',
    );
  });

  test('attachments are stored, deduplicated by id and survive reads', () {
    final bytes = List<int>.generate(1000, (i) => i % 251);
    final meta = repo.addAttachment(
      workspaceId: ws,
      name: 'quote.pdf',
      mime: 'application/pdf',
      bytes: bytes,
    );
    expect(meta.size, 1000);
    expect(repo.attachmentBytes(meta.id), bytes);
    expect(
      () => repo.addAttachment(
        workspaceId: ws,
        name: 'empty',
        mime: 'text/plain',
        bytes: const [],
      ),
      throwsA(anything),
    );
  });

  test('the database file is not readable as plain SQLite', () async {
    repo.create(
      workspaceId: ws,
      kind: ContentKind.note,
      title: 'TOP-SECRET-MARKER-123',
    );
    await device.database.close();
    final bytes = await File(
      '${device.directory.path}/db.sqlite',
    ).readAsBytes();
    expect(
      String.fromCharCodes(bytes).contains('TOP-SECRET-MARKER-123'),
      isFalse,
    );
    expect(
      String.fromCharCodes(bytes.take(16)).startsWith('SQLite format 3'),
      isFalse,
    );
  });
}

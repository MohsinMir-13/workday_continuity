import 'package:flutter_test/flutter_test.dart';
import 'package:workday_continuity/data/backup_service.dart';
import 'package:workday_continuity/data/content_repository.dart';
import 'package:workday_continuity/domain/content_item.dart';
import 'package:workday_continuity/domain/workspace_models.dart';
import 'package:workday_continuity/security/key_vault.dart';

import '../support/test_db.dart';

void main() {
  late TestDevice source;
  late TestDevice target;
  const ws = 'p-one';

  setUp(() async {
    source = await TestDevice.create('dev-src', seed: 3);
    target = await TestDevice.create('dev-dst', seed: 4);
    source.repo.ensureWorkspace(
      id: ws,
      name: 'Personal',
      mode: WorkspaceMode.personal,
    );
    target.repo.ensureWorkspace(
      id: ws,
      name: 'Personal',
      mode: WorkspaceMode.personal,
    );
  });
  tearDown(() async {
    await source.dispose();
    await target.dispose();
  });

  test(
    'passphrase backup restores items, attachments and deleted state',
    () async {
      final att = source.repo.addAttachment(
        workspaceId: ws,
        name: 'a.txt',
        mime: 'text/plain',
        bytes: List.filled(500, 65),
      );
      final keep = source.repo.create(
        workspaceId: ws,
        kind: ContentKind.document,
        title: 'Spec',
        attachmentIds: [att.id],
      );
      final gone = source.repo.create(
        workspaceId: ws,
        kind: ContentKind.note,
        title: 'trash me',
      );
      source.repo.softDelete(gone.id);

      final file = await BackupService(source.repo).export(
        workspaceIds: [ws],
        passphrase: 'backup passphrase 1',
        kdf: KdfParams.test,
      );
      final summary = await BackupService(
        target.repo,
      ).restore(file, passphrase: 'backup passphrase 1');

      expect(summary.itemsAdded, 2);
      expect(target.repo.get(keep.id)!.title, 'Spec');
      expect(target.repo.get(gone.id)!.deleted, isTrue);
      expect(target.repo.attachmentBytes(att.id), List.filled(500, 65));
    },
  );

  test('the backup file does not contain readable content', () async {
    source.repo.create(
      workspaceId: ws,
      kind: ContentKind.note,
      title: 'CONFIDENTIAL-MARKER-77',
    );
    final file = await BackupService(source.repo).export(
      workspaceIds: [ws],
      passphrase: 'backup passphrase 1',
      kdf: KdfParams.test,
    );
    expect(
      String.fromCharCodes(file).contains('CONFIDENTIAL-MARKER-77'),
      isFalse,
    );
  });

  test(
    'wrong passphrase and corrupted files fail without changing anything',
    () async {
      source.repo.create(workspaceId: ws, kind: ContentKind.note, title: 'x');
      final file = await BackupService(source.repo).export(
        workspaceIds: [ws],
        passphrase: 'backup passphrase 1',
        kdf: KdfParams.test,
      );
      final service = BackupService(target.repo);
      await expectLater(
        service.restore(file, passphrase: 'another passphrase'),
        throwsA(anything),
      );
      final corrupted = List<int>.of(file)..[file.length - 5] ^= 0xff;
      await expectLater(
        service.restore(corrupted, passphrase: 'backup passphrase 1'),
        throwsA(anything),
      );
      await expectLater(
        service.restore('not a backup'.codeUnits, passphrase: 'x'),
        throwsA(anything),
      );
      expect(target.repo.query(ItemQuery(workspaceId: ws)), isEmpty);
    },
  );

  test('restoring merges and never overwrites newer local edits', () async {
    final item = source.repo.create(
      workspaceId: ws,
      kind: ContentKind.task,
      title: 'Original',
    );
    final file = await BackupService(source.repo).export(
      workspaceIds: [ws],
      passphrase: 'backup passphrase 1',
      kdf: KdfParams.test,
    );
    await BackupService(
      target.repo,
    ).restore(file, passphrase: 'backup passphrase 1');
    target.repo.update(item.id, {'state': 'done'});
    await BackupService(
      target.repo,
    ).restore(file, passphrase: 'backup passphrase 1');
    expect(target.repo.get(item.id)!.state, TaskState.done);
  });

  test('recovery-key backups work too', () async {
    source.repo.create(workspaceId: ws, kind: ContentKind.idea, title: 'idea');
    final key = RecoveryKey.generate();
    final file = await BackupService(
      source.repo,
    ).export(workspaceIds: [ws], recoveryKey: key);
    final summary = await BackupService(
      target.repo,
    ).restore(file, recoveryKey: key);
    expect(summary.itemsAdded, 1);
  });

  test('exactly one secret must be supplied', () async {
    await expectLater(
      BackupService(source.repo).export(workspaceIds: [ws]),
      throwsArgumentError,
    );
  });
}

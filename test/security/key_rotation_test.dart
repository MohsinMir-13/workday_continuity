import 'package:flutter_test/flutter_test.dart';
import 'package:workday_continuity/data/encrypted_database.dart';
import 'package:workday_continuity/data/content_repository.dart';
import 'package:workday_continuity/domain/content_item.dart';
import 'package:workday_continuity/domain/workspace_models.dart';
import 'package:workday_continuity/security/key_vault.dart';
import 'dart:io';

void main() {
  late Directory dir;
  late MemorySecretStore store;
  late KeyVault vault;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('wcc-rotate-');
    store = MemorySecretStore();
    vault = KeyVault(store: store);
  });
  tearDown(() => dir.delete(recursive: true));

  Future<EncryptedDatabase> open() async {
    final db = EncryptedDatabase(
      vault,
      databasePath: '${dir.path}/db.sqlite',
      applyAppleBackupExclusion: false,
    );
    await db.open();
    return db;
  }

  test('rotation re-keys the database and old data stays readable', () async {
    var db = await open();
    var repo = ContentRepository(db, deviceId: 'd1');
    repo.ensureWorkspace(id: 'ws', name: 'W', mode: WorkspaceMode.shared);
    repo.create(workspaceId: 'ws', kind: ContentKind.note, title: 'kept');
    final before = await vault.databaseKeyHex();

    final newKey = await vault.beginDatabaseKeyRotation();
    db.rekey(newKey);
    await vault.finishDatabaseKeyRotation();
    expect(await vault.databaseKeyHex(), newKey);
    expect(newKey, isNot(before));
    await db.close();

    db = await open();
    repo = ContentRepository(db, deviceId: 'd1');
    expect(repo.query(ItemQuery(workspaceId: 'ws')).single.title, 'kept');
    await db.close();
  });

  test(
    'a crash after re-keying but before commit is recovered on the next open',
    () async {
      var db = await open();
      ContentRepository(db, deviceId: 'd1')
        ..ensureWorkspace(id: 'ws', name: 'W', mode: WorkspaceMode.shared)
        ..create(workspaceId: 'ws', kind: ContentKind.note, title: 'survives');
      final newKey = await vault.beginDatabaseKeyRotation();
      db.rekey(newKey);
      await db.close(); // "crash": commit never ran
      expect(await vault.databaseKeyHex(), isNot(newKey));

      db = await open(); // old key fails, pending key works and is committed
      expect(await vault.databaseKeyHex(), newKey);
      expect(
        ContentRepository(
          db,
          deviceId: 'd1',
        ).query(ItemQuery(workspaceId: 'ws')).single.title,
        'survives',
      );
      expect(await vault.pendingDatabaseKeyHex(), isNull);
      await db.close();
    },
  );

  test('a crash before re-keying leaves the old key in force', () async {
    var db = await open();
    await vault.beginDatabaseKeyRotation(); // never re-keyed
    final key = await vault.databaseKeyHex();
    await db.close();
    db = await open();
    expect(await vault.databaseKeyHex(), key);
    await db.close();
  });

  test('with a passphrase, rotation needs it and keeps it working', () async {
    await vault.enablePassphrase('correct horse battery');
    var db = await open();
    await expectLater(vault.beginDatabaseKeyRotation(), throwsArgumentError);
    await expectLater(
      vault.beginDatabaseKeyRotation(passphrase: 'wrong passphrase!'),
      throwsA(isA<WrongSecretException>()),
    );
    final newKey = await vault.beginDatabaseKeyRotation(
      passphrase: 'correct horse battery',
    );
    db.rekey(newKey);
    await vault.finishDatabaseKeyRotation();
    await db.close();

    vault.lock();
    await vault.unlockWithPassphrase('correct horse battery');
    expect(await vault.databaseKeyHex(), newKey);
    db = await open();
    await db.close();
  });

  test(
    'the old recovery key stops working and quick unlock is cleared',
    () async {
      await vault.enablePassphrase('correct horse battery');
      final recovery = await vault.createRecoveryKey();
      var db = await open();
      final newKey = await vault.beginDatabaseKeyRotation(
        passphrase: 'correct horse battery',
      );
      db.rekey(newKey);
      expect(await vault.finishDatabaseKeyRotation(), isTrue);
      await db.close();
      vault.lock();
      await expectLater(
        vault.unlockWithRecoveryKey(recovery),
        throwsA(isA<StateError>()),
      );
    },
  );

  test('rekey refuses malformed keys', () async {
    final db = await open();
    expect(() => db.rekey('short'), throwsArgumentError);
    expect(
      () => db.rekey("0' ; DROP TABLE items; --${'0' * 50}"),
      throwsArgumentError,
    );
    await db.close();
  });
}

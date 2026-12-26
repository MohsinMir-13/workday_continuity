import 'dart:io';

import 'package:workday_continuity/data/content_repository.dart';
import 'package:workday_continuity/data/encrypted_database.dart';
import 'package:workday_continuity/domain/workspace_models.dart';
import 'package:workday_continuity/security/key_vault.dart';

class FixedKey implements DatabaseKeyProvider {
  FixedKey(this.hex);
  final String hex;
  @override
  Future<String> databaseKeyHex() async => hex;
}

/// One encrypted database plus repository in a temp directory, for one fake device.
class TestDevice {
  TestDevice._(this.id, this.directory, this.database, this.repo);

  final String id;
  final Directory directory;
  final EncryptedDatabase database;
  final ContentRepository repo;

  static Future<TestDevice> create(String id, {int seed = 1}) async {
    final directory = await Directory.systemTemp.createTemp('wcc-test-$id-');
    final key = List.generate(
      64,
      (i) => ((i * 7 + seed) % 16).toRadixString(16),
    ).join();
    final database = EncryptedDatabase(
      FixedKey(key),
      databasePath: '${directory.path}/db.sqlite',
      applyAppleBackupExclusion: false,
    );
    await database.open();
    return TestDevice._(
      id,
      directory,
      database,
      ContentRepository(database, deviceId: id),
    );
  }

  /// Declares [peer] a trusted device and a member of [workspaceId] here.
  void trust(TestDevice peer, String workspaceId) {
    database.saveTrustedDevice(
      id: peer.id,
      displayName: peer.id,
      publicKey: 'key-${peer.id}',
    );
    repo.ensureWorkspace(
      id: workspaceId,
      name: 'Shared',
      mode: WorkspaceMode.shared,
    );
    repo.addMember(workspaceId, peer.id);
  }

  Future<void> dispose() async {
    await database.close();
    await directory.delete(recursive: true);
  }
}

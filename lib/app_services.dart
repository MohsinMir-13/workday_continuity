import 'dart:io';

import 'package:flutter/foundation.dart';

import 'bridge/extension_bridge.dart';
import 'data/backup_service.dart';
import 'data/content_repository.dart';
import 'data/encrypted_database.dart';
import 'domain/sync_models.dart';
import 'domain/workspace_models.dart';
import 'relay/relay_api.dart';
import 'relay/relay_key_store.dart';
import 'relay/relay_sync.dart';
import 'security/key_vault.dart';
import 'security/pairing_service.dart';
import 'sync/sync_session.dart';

/// Ensures only one radio/socket role (pairing host, sync host, ...) is active
/// at a time, since Bonjour services and the BLE peripheral are shared.
class TransportLease {
  String? _owner;
  String? get owner => _owner;

  bool tryAcquire(String owner) {
    if (_owner != null && _owner != owner) return false;
    _owner = owner;
    return true;
  }

  void release(String owner) {
    if (_owner == owner) _owner = null;
  }
}

/// Everything that exists only while the vault is unlocked. Disposing it
/// closes the database, stops listeners and wipes identity key material.
class AppServices extends ChangeNotifier {
  AppServices._({
    required this.vault,
    required this.database,
    required this.repo,
    required this.pairing,
    required this.directory,
    required this.syncHost,
    required this.syncClient,
    required this.backup,
    required this.bridge,
    required this.relayKeys,
    required this.deviceName,
    required String profileId,
    required String workspaceId,
  }) : _profileId = profileId,
       _workspaceId = workspaceId;

  final KeyVault vault;
  final EncryptedDatabase database;
  final ContentRepository repo;
  final PairingService pairing;
  final DatabaseTrustedDeviceStore directory;
  final SyncHost syncHost;
  final SyncClient syncClient;
  final BackupService backup;
  final ExtensionBridge bridge;
  final RelayKeyStore relayKeys;
  final String deviceName;
  final TransportLease lease = TransportLease();
  bool _disposed = false;
  String _profileId;
  String _workspaceId;

  String get deviceId => pairing.identity.deviceId;
  String get activeProfileId => _profileId;
  String get activeWorkspaceId => _workspaceId;
  Workspace? get activeWorkspace => repo.workspace(_workspaceId);

  static bool get bridgeSupported =>
      !kIsWeb && (Platform.isMacOS || Platform.isWindows || Platform.isLinux);

  static String defaultDeviceName() {
    final os = Platform.operatingSystem;
    return '${os[0].toUpperCase()}${os.substring(1)} device';
  }

  static Future<AppServices> open(
    KeyVault vault, {
    String? databasePath,
  }) async {
    final database = EncryptedDatabase(vault, databasePath: databasePath);
    await database.open();
    PairingService? pairing;
    try {
      final deviceName = database.setting('device_name') ?? defaultDeviceName();
      final directory = DatabaseTrustedDeviceStore(database);
      pairing = await PairingService.create(
        vault: vault,
        deviceStore: directory,
        displayName: deviceName,
      );
      final repo = ContentRepository(
        database,
        deviceId: pairing.identity.deviceId,
      );

      // First run (or a lost setting): make sure a profile and workspace exist.
      var profileId = database.setting('active_profile');
      final known = database.profiles().map((p) => p['id'] as String).toList();
      if (profileId == null || !known.contains(profileId)) {
        if (known.isEmpty) {
          profileId = ContentRepository.newId();
          database.saveProfile(id: profileId, name: 'Me');
        } else {
          profileId = known.first;
        }
        database.putSetting('active_profile', profileId);
      }
      repo.ensureWorkspace(
        id: 'p-$profileId',
        name: 'Personal',
        mode: WorkspaceMode.personal,
        profileId: profileId,
      );
      var workspaceId =
          database.setting('active_workspace_$profileId') ?? 'p-$profileId';
      if (repo.workspace(workspaceId) == null) workspaceId = 'p-$profileId';

      final handshake = TrustedSessionHandshake(
        identity: pairing.identity,
        directory: directory,
      );
      late final AppServices services;
      final relayKeys = RelayKeyStore(database);
      final bridge = ExtensionBridge(
        database: database,
        repo: repo,
        activeWorkspaceId: () => services.activeWorkspaceId,
      );
      services = AppServices._(
        vault: vault,
        database: database,
        repo: repo,
        pairing: pairing,
        directory: directory,
        syncHost: SyncHost(
          handshake: handshake,
          repo: repo,
          relayKeys: relayKeys,
        ),
        syncClient: SyncClient(
          handshake: handshake,
          repo: repo,
          relayKeys: relayKeys,
        ),
        backup: BackupService(repo),
        bridge: bridge,
        relayKeys: relayKeys,
        deviceName: deviceName,
        profileId: profileId,
        workspaceId: workspaceId,
      );
      if (bridgeSupported && database.setting('bridge_enabled') == '1') {
        try {
          await bridge.start();
        } catch (_) {
          // The bridge is optional; the app still opens if the port is busy.
        }
      }
      return services;
    } catch (_) {
      pairing?.dispose();
      await database.close();
      rethrow;
    }
  }

  // ---- profiles and workspaces ------------------------------------------

  List<LocalProfile> profiles() => database
      .profiles()
      .map(
        (row) => LocalProfile(
          id: row['id'] as String,
          displayName: row['display_name'] as String,
          createdAt: DateTime.parse(row['created_at'] as String),
        ),
      )
      .toList();

  List<Workspace> workspaces() => repo.workspaces(profileId: _profileId);

  void setActiveWorkspace(String id) {
    if (repo.workspace(id) == null) return;
    _workspaceId = id;
    database.putSetting('active_workspace_$_profileId', id);
    notifyListeners();
  }

  Workspace createSharedWorkspace(String name) {
    final workspace = repo.ensureWorkspace(
      id: ContentRepository.newId(),
      name: name,
      mode: WorkspaceMode.shared,
    );
    setActiveWorkspace(workspace.id);
    return workspace;
  }

  String createProfile(String name) {
    final id = ContentRepository.newId();
    database.saveProfile(
      id: id,
      name: name.trim().isEmpty ? 'Profile' : name.trim(),
    );
    repo.ensureWorkspace(
      id: 'p-$id',
      name: 'Personal',
      mode: WorkspaceMode.personal,
      profileId: id,
    );
    return id;
  }

  void renameWorkspace(String id, String name) {
    if (name.trim().isEmpty) return;
    repo.renameWorkspace(id, name.trim());
    notifyListeners();
  }

  void renameProfile(String id, String name) {
    if (name.trim().isEmpty) return;
    database.saveProfile(id: id, name: name.trim());
    notifyListeners();
  }

  void switchProfile(String id) {
    if (!profiles().any((p) => p.id == id)) return;
    _profileId = id;
    database.putSetting('active_profile', id);
    var workspaceId = database.setting('active_workspace_$id') ?? 'p-$id';
    if (repo.workspace(workspaceId) == null) workspaceId = 'p-$id';
    _workspaceId = workspaceId;
    notifyListeners();
  }

  /// Permanently deletes a profile and its personal workspace data.
  bool deleteProfile(String id) {
    if (id == _profileId || profiles().length <= 1) return false;
    final workspaceId = 'p-$id';
    database.transaction(() {
      for (final table in const [
        'items',
        'attachments',
        'field_conflicts',
        'categories',
        'workspace_members',
      ]) {
        database.db.execute('DELETE FROM $table WHERE workspace_id = ?', [
          workspaceId,
        ]);
      }
      database.db.execute('DELETE FROM workspaces WHERE id = ?', [workspaceId]);
      database.deleteSetting('active_workspace_$id');
      database.deleteProfile(id);
    });
    repo.revision.value++;
    notifyListeners();
    return true;
  }

  // ---- devices ------------------------------------------------------------

  List<PairedDevice> trustedDevices() => database
      .trustedDevices()
      .map(
        (row) => PairedDevice(
          id: row['id'] as String,
          displayName: row['display_name'] as String,
          publicKey: row['public_key'] as String,
          addedAt: DateTime.parse(row['added_at'] as String),
          revokedAt: row['revoked_at'] == null
              ? null
              : DateTime.parse(row['revoked_at'] as String),
        ),
      )
      .toList();

  /// Called after a pairing completes: the peer joins the workspace that the
  /// invitation named. On the joining side the workspace is created locally.
  void onPeerPaired({
    required String peerDeviceId,
    required String workspaceId,
  }) {
    if (repo.workspace(workspaceId) == null) {
      repo.ensureWorkspace(
        id: workspaceId,
        name: 'Shared workspace',
        mode: WorkspaceMode.shared,
      );
    }
    repo.addMember(workspaceId, peerDeviceId);
    notifyListeners();
  }

  /// Revocation takes effect immediately: the device loses trust and every
  /// workspace membership, so any open or future sync session is refused.
  void revokeDevice(String id) {
    // Workspaces the device could read: start a new relay key epoch for each.
    final workspaceIds = database.db
        .select(
          'SELECT workspace_id FROM workspace_members WHERE device_id = ?',
          [id],
        )
        .map((r) => r['workspace_id'] as String)
        .toList();
    database.revokeDevice(id);
    repo.removeDeviceEverywhere(id);
    relayKeys.onDeviceRevoked(id, workspaceIds);
    notifyListeners();
  }

  // ---- database key rotation ----------------------------------------------

  /// Replaces the SQLCipher key. Returns a new recovery key to show the person
  /// if they had one (the old one stopped working), otherwise null.
  /// Quick unlock is switched off and has to be turned on again.
  Future<String?> rotateDatabaseKey({String? passphrase}) async {
    final newKeyHex = await vault.beginDatabaseKeyRotation(
      passphrase: passphrase,
    );
    database.rekey(newKeyHex);
    final hadRecovery = await vault.finishDatabaseKeyRotation();
    return hadRecovery ? await vault.createRecoveryKey() : null;
  }

  // ---- optional relay -----------------------------------------------------

  String? get relayUrl => database.setting('relay.url');
  bool get relayEnrolled =>
      database.setting('relay.enrolled') == relayUrl && relayUrl != null;

  RelayApi _relayApi() {
    final url = relayUrl;
    if (url == null)
      throw const RelayException(0, 'no_relay', 'Set the relay address first.');
    return RelayApi(baseUrl: url, identity: pairing.identity);
  }

  /// Registers this device with a self-hosted relay using a one-time token.
  Future<void> enrollRelay(String url, String token) async {
    final cleaned = url.trim().replaceAll(RegExp(r'/+$'), '');
    final api = RelayApi(baseUrl: cleaned, identity: pairing.identity);
    await api.health();
    await api.enroll(token, deviceName);
    database.putSetting('relay.url', cleaned);
    database.putSetting('relay.enrolled', cleaned);
    notifyListeners();
  }

  void forgetRelay() {
    database.deleteSetting('relay.url');
    database.deleteSetting('relay.enrolled');
    notifyListeners();
  }

  bool relayEnabledFor(String workspaceId) => relayKeys.hasKeys(workspaceId);

  /// Creates the workspace key set. Other members receive it the next time
  /// they sync directly with this device.
  void enableRelayFor(String workspaceId) {
    relayKeys.enable(workspaceId);
    notifyListeners();
  }

  Future<RelaySyncResult> syncViaRelay(
    String workspaceId, {
    void Function(String)? onProgress,
  }) {
    final workspace = repo.workspace(workspaceId);
    if (workspace == null || workspace.mode != WorkspaceMode.shared) {
      throw const RelayException(
        0,
        'not_shared',
        'Only shared workspaces can use the relay.',
      );
    }
    return RelaySync(
      repo: repo,
      keys: relayKeys,
      api: _relayApi(),
      selfDeviceId: deviceId,
      onProgress: onProgress,
    ).sync(workspaceId);
  }

  // ---- extension bridge ---------------------------------------------------

  Future<void> setBridgeEnabled(bool enabled) async {
    if (!bridgeSupported) return;
    if (enabled) {
      await bridge.start();
      database.putSetting('bridge_enabled', '1');
    } else {
      await bridge.stop();
      database.putSetting('bridge_enabled', '0');
    }
    notifyListeners();
  }

  /// Stops listeners, wipes identity material and closes the database.
  Future<void> shutdown() async {
    if (_disposed) return;
    _disposed = true;
    await bridge.stop();
    await syncHost.stop();
    pairing.dispose();
    await database.close();
  }
}

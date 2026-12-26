import 'dart:convert';
import 'dart:io';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:flutter/foundation.dart';
import 'package:workday_local_storage/workday_local_storage.dart';
import '../security/key_vault.dart';

/// SQLCipher database. SQLCipher is selected at build time by the sqlite3
/// Dart build hook; open() fails closed if the cipher is not present.
class EncryptedDatabase {
  EncryptedDatabase(
    this._vault, {
    String? databasePath,
    bool applyAppleBackupExclusion = true,
  }) : _databasePathOverride = databasePath,
       _applyAppleBackupExclusion = applyAppleBackupExclusion;

  final DatabaseKeyProvider _vault;
  final String? _databasePathOverride;
  final bool _applyAppleBackupExclusion;
  Database? _db;

  Future<void> open() async {
    if (_db != null) return;

    final directory = _databasePathOverride == null
        ? await getApplicationSupportDirectory()
        : Directory(p.dirname(_databasePathOverride!));
    await Directory(directory.path).create(recursive: true);
    if (_databasePathOverride == null &&
        _applyAppleBackupExclusion &&
        (defaultTargetPlatform == TargetPlatform.iOS ||
            defaultTargetPlatform == TargetPlatform.macOS)) {
      // Keep local-only app data out of iCloud/device backups. Fail closed if
      // the native file-protection plugin is missing or the policy cannot apply.
      await WorkdayLocalStorage.excludeDirectoryFromBackup(directory.path);
    }
    final databasePath =
        _databasePathOverride ??
        p.join(directory.path, 'workday_continuity.db');
    final keyHex = await _vault.databaseKeyHex();

    Database db;
    var recoveredPendingKey = false;
    try {
      db = _openWithKey(databasePath, keyHex);
    } on SqliteException {
      // A rotation may have been interrupted after the database was re-keyed
      // but before the vault was updated: try the pending key.
      final vault = _vault;
      final pending = vault is RotatingKeyProvider
          ? await vault.pendingDatabaseKeyHex()
          : null;
      if (pending == null) rethrow;
      db = _openWithKey(databasePath, pending);
      recoveredPendingKey = true;
    }
    try {
      db.execute('PRAGMA cipher_memory_security = ON');
      db.execute('PRAGMA foreign_keys = ON');
      db.execute('PRAGMA secure_delete = ON');
      db.execute('PRAGMA temp_store = MEMORY');
      db.execute('PRAGMA journal_mode = WAL');

      _createSchema(db);
      _db = db;
    } catch (_) {
      db.close();
      rethrow;
    }
    if (recoveredPendingKey) {
      await (_vault as RotatingKeyProvider).commitDatabaseKeyRotation();
    }
  }

  /// Opens the file and proves the key is right before returning.
  static Database _openWithKey(String path, String keyHex) {
    if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(keyHex)) {
      throw StateError('Database key has an invalid format.');
    }
    // Do not open a normal SQLite database and assume PRAGMA key encrypts it.
    // The sqlite3 build hook must link SQLCipher4. Set the raw 256-bit key as
    // the very first database operation (before SELECT/CREATE/PRAGMA foreign_keys).
    final db = sqlite3.open(path);
    try {
      db.execute("PRAGMA key = \"x'$keyHex'\";");
      final cipherRows = db.select('PRAGMA cipher_version');
      if (cipherRows.isEmpty ||
          cipherRows.first.values.isEmpty ||
          cipherRows.first.values.first == null) {
        throw StateError(
          'SQLCipher is not loaded. Refusing to open an unencrypted database.',
        );
      }
      // Force key verification before touching application schema.
      db.select('SELECT count(*) FROM sqlite_master');
      return db;
    } catch (_) {
      db.close();
      rethrow;
    }
  }

  /// Re-encrypts the open database in place under [newKeyHex] (SQLCipher rekey).
  /// WAL mode is left for the duration because rekey needs a plain journal.
  void rekey(String newKeyHex) {
    if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(newKeyHex)) {
      throw ArgumentError('Database key must be 64 hex characters.');
    }
    final database = db;
    database.execute('PRAGMA wal_checkpoint(TRUNCATE)');
    database.execute('PRAGMA journal_mode = DELETE');
    database.execute("PRAGMA rekey = \"x'$newKeyHex'\";");
    database.select('SELECT count(*) FROM sqlite_master');
    database.execute('PRAGMA journal_mode = WAL');
  }

  void _createSchema(Database db) {
    db.execute('''
      CREATE TABLE IF NOT EXISTS profiles (
        id TEXT PRIMARY KEY,
        display_name TEXT NOT NULL,
        created_at TEXT NOT NULL
      )
    ''');
    db.execute('''
      CREATE TABLE IF NOT EXISTS trusted_devices (
        id TEXT PRIMARY KEY,
        display_name TEXT NOT NULL,
        public_key TEXT NOT NULL,
        added_at TEXT NOT NULL,
        revoked_at TEXT,
        trust_state TEXT NOT NULL DEFAULT 'trusted'
      )
    ''');
    // Upgrade databases created by the earlier prototype.
    final deviceColumns = db
        .select('PRAGMA table_info(trusted_devices)')
        .map((r) => r['name'] as String)
        .toSet();
    if (!deviceColumns.contains('trust_state')) {
      db.execute(
        "ALTER TABLE trusted_devices ADD COLUMN trust_state TEXT NOT NULL DEFAULT 'trusted'",
      );
    }
    db.execute('''
      CREATE TABLE IF NOT EXISTS workspaces (
        id TEXT PRIMARY KEY,
        name TEXT NOT NULL,
        mode TEXT NOT NULL,
        created_at TEXT NOT NULL
      )
    ''');
    db.execute('''
      CREATE TABLE IF NOT EXISTS sync_outbox (
        id TEXT PRIMARY KEY,
        workspace_id TEXT NOT NULL,
        payload BLOB NOT NULL,
        created_at TEXT NOT NULL,
        attempts INTEGER NOT NULL DEFAULT 0
      )
    ''');
    db.execute('''
      CREATE TABLE IF NOT EXISTS conflict_records (
        id TEXT PRIMARY KEY,
        entity_id TEXT NOT NULL,
        local_version BLOB NOT NULL,
        remote_version BLOB NOT NULL,
        detected_at TEXT NOT NULL,
        resolved_at TEXT
      )
    ''');
    _createContentSchema(db);
    db.execute('PRAGMA user_version = 4');
  }

  /// Schema v3: replicated content, attachments, memberships, conflicts,
  /// settings, categories and browser-extension clients. All statements are
  /// idempotent so databases from earlier prototypes upgrade in place.
  void _createContentSchema(Database db) {
    final workspaceColumns = db
        .select('PRAGMA table_info(workspaces)')
        .map((r) => r['name'] as String)
        .toSet();
    if (!workspaceColumns.contains('profile_id')) {
      db.execute('ALTER TABLE workspaces ADD COLUMN profile_id TEXT');
    }
    db.execute('''
      CREATE TABLE IF NOT EXISTS items (
        id TEXT PRIMARY KEY,
        workspace_id TEXT NOT NULL,
        state_json TEXT NOT NULL,
        digest TEXT NOT NULL,
        kind TEXT NOT NULL,
        category TEXT NOT NULL,
        item_state TEXT NOT NULL,
        priority INTEGER NOT NULL,
        due_at INTEGER,
        parent_id TEXT,
        title TEXT NOT NULL,
        tags TEXT NOT NULL,
        deleted INTEGER NOT NULL,
        created_ms INTEGER NOT NULL,
        updated_ms INTEGER NOT NULL,
        search TEXT NOT NULL
      )
    ''');
    db.execute(
      'CREATE INDEX IF NOT EXISTS items_ws_updated ON items(workspace_id, deleted, updated_ms DESC)',
    );
    db.execute(
      'CREATE INDEX IF NOT EXISTS items_ws_due ON items(workspace_id, deleted, due_at)',
    );
    db.execute('CREATE INDEX IF NOT EXISTS items_parent ON items(parent_id)');
    db.execute('''
      CREATE TABLE IF NOT EXISTS attachments (
        id TEXT PRIMARY KEY,
        workspace_id TEXT NOT NULL,
        name TEXT NOT NULL,
        mime TEXT NOT NULL,
        size INTEGER NOT NULL,
        sha256 TEXT NOT NULL,
        data BLOB NOT NULL,
        created_at TEXT NOT NULL
      )
    ''');
    db.execute('''
      CREATE TABLE IF NOT EXISTS field_conflicts (
        id TEXT PRIMARY KEY,
        workspace_id TEXT NOT NULL,
        item_id TEXT NOT NULL,
        field TEXT NOT NULL,
        kept_json TEXT NOT NULL,
        discarded_json TEXT NOT NULL,
        discarded_stamp TEXT NOT NULL,
        detected_at TEXT NOT NULL
      )
    ''');
    db.execute('''
      CREATE TABLE IF NOT EXISTS workspace_members (
        workspace_id TEXT NOT NULL,
        device_id TEXT NOT NULL,
        added_at TEXT NOT NULL,
        PRIMARY KEY (workspace_id, device_id)
      )
    ''');
    db.execute('''
      CREATE TABLE IF NOT EXISTS categories (
        workspace_id TEXT NOT NULL,
        path TEXT NOT NULL,
        PRIMARY KEY (workspace_id, path)
      )
    ''');
    db.execute('''
      CREATE TABLE IF NOT EXISTS settings (
        key TEXT PRIMARY KEY,
        value TEXT NOT NULL
      )
    ''');
    // Schema v4: optional relay. Keys live inside the encrypted database.
    db.execute('''
      CREATE TABLE IF NOT EXISTS relay_key_meta (
        workspace_id TEXT PRIMARY KEY,
        index_key TEXT NOT NULL
      )
    ''');
    db.execute('''
      CREATE TABLE IF NOT EXISTS relay_keys (
        workspace_id TEXT NOT NULL,
        epoch INTEGER NOT NULL,
        key TEXT NOT NULL,
        PRIMARY KEY (workspace_id, epoch)
      )
    ''');
    db.execute('''
      CREATE TABLE IF NOT EXISTS relay_pushed (
        workspace_id TEXT NOT NULL,
        item_id TEXT NOT NULL,
        digest TEXT NOT NULL,
        PRIMARY KEY (workspace_id, item_id)
      )
    ''');
    db.execute('''
      CREATE TABLE IF NOT EXISTS relay_blobs (
        workspace_id TEXT NOT NULL,
        attachment_id TEXT NOT NULL,
        PRIMARY KEY (workspace_id, attachment_id)
      )
    ''');
    db.execute('''
      CREATE TABLE IF NOT EXISTS relay_stale_index (
        workspace_id TEXT NOT NULL,
        index_key TEXT NOT NULL,
        PRIMARY KEY (workspace_id, index_key)
      )
    ''');
    db.execute('''
      CREATE TABLE IF NOT EXISTS relay_pending_removals (
        workspace_id TEXT NOT NULL,
        device_id TEXT NOT NULL,
        PRIMARY KEY (workspace_id, device_id)
      )
    ''');
    db.execute('''
      CREATE TABLE IF NOT EXISTS extension_clients (
        id TEXT PRIMARY KEY,
        name TEXT NOT NULL,
        token_hash TEXT NOT NULL,
        created_at TEXT NOT NULL,
        last_seen_at TEXT,
        revoked_at TEXT
      )
    ''');
  }

  // ---- generic helpers -------------------------------------------------

  int _savepointDepth = 0;

  /// Runs [body] in an immediate transaction; rolls back on any error.
  /// Calls nested inside another transaction use a savepoint, so a failure in
  /// the inner body rolls back only that part and rethrows to the outer one.
  T transaction<T>(T Function() body) {
    final database = db;
    if (!database.autocommit) {
      final name = 'sp_${_savepointDepth++}';
      database.execute('SAVEPOINT $name');
      try {
        final result = body();
        database.execute('RELEASE $name');
        return result;
      } catch (_) {
        database.execute('ROLLBACK TO $name');
        database.execute('RELEASE $name');
        rethrow;
      } finally {
        _savepointDepth--;
      }
    }
    database.execute('BEGIN IMMEDIATE');
    try {
      final result = body();
      database.execute('COMMIT');
      return result;
    } catch (_) {
      database.execute('ROLLBACK');
      rethrow;
    }
  }

  String? setting(String key) {
    final rows = db.select('SELECT value FROM settings WHERE key = ?', [key]);
    return rows.isEmpty ? null : rows.first['value'] as String;
  }

  void putSetting(String key, String value) => db.execute(
    'INSERT INTO settings(key, value) VALUES (?, ?) '
    'ON CONFLICT(key) DO UPDATE SET value = excluded.value',
    [key, value],
  );

  void deleteSetting(String key) =>
      db.execute('DELETE FROM settings WHERE key = ?', [key]);

  /// A device is trusted only while it has not been revoked.
  Map<String, Object?>? activeTrustedDevice(String id) {
    final rows = db.select(
      'SELECT id, display_name, public_key, added_at FROM trusted_devices '
      "WHERE id = ? AND revoked_at IS NULL AND trust_state = 'trusted'",
      [id],
    );
    return rows.isEmpty ? null : Map<String, Object?>.from(rows.first);
  }

  void deleteProfile(String id) =>
      db.execute('DELETE FROM profiles WHERE id = ?', [id]);

  Database get db {
    final value = _db;
    if (value == null) throw StateError('Encrypted database is not open.');
    return value;
  }

  Future<void> close() async {
    _db?.close();
    _db = null;
  }

  void saveProfile({required String id, required String name}) {
    db.execute(
      'INSERT INTO profiles(id, display_name, created_at) VALUES (?, ?, ?) '
      'ON CONFLICT(id) DO UPDATE SET display_name = excluded.display_name',
      [id, name, DateTime.now().toUtc().toIso8601String()],
    );
  }

  List<Map<String, Object?>> profiles() => db
      .select(
        'SELECT id, display_name, created_at FROM profiles ORDER BY created_at',
      )
      .map((row) => Map<String, Object?>.from(row))
      .toList();

  void saveTrustedDevice({
    required String id,
    required String displayName,
    required String publicKey,
  }) {
    db.execute(
      'INSERT INTO trusted_devices '
      '(id, display_name, public_key, added_at, revoked_at, trust_state) '
      'VALUES (?, ?, ?, ?, NULL, ?) '
      'ON CONFLICT(id) DO UPDATE SET '
      'display_name = excluded.display_name, public_key = excluded.public_key, '
      'revoked_at = NULL, trust_state = excluded.trust_state',
      [
        id,
        displayName,
        publicKey,
        DateTime.now().toUtc().toIso8601String(),
        'trusted',
      ],
    );
  }

  void revokeDevice(String id) {
    db.execute(
      "UPDATE trusted_devices SET revoked_at = ?, trust_state = 'revoked' WHERE id = ?",
      [DateTime.now().toUtc().toIso8601String(), id],
    );
  }

  List<Map<String, Object?>> trustedDevices() => db
      .select(
        'SELECT id, display_name, public_key, added_at, revoked_at, trust_state '
        'FROM trusted_devices ORDER BY added_at',
      )
      .map((row) => Map<String, Object?>.from(row))
      .toList();

  void enqueue({
    required String id,
    required String workspaceId,
    required List<int> payload,
  }) {
    db.execute(
      'INSERT OR REPLACE INTO sync_outbox(id, workspace_id, payload, created_at) '
      'VALUES (?, ?, ?, ?)',
      [id, workspaceId, payload, DateTime.now().toUtc().toIso8601String()],
    );
  }

  List<Map<String, Object?>> pendingOutbox() => db
      .select(
        'SELECT id, workspace_id, payload, created_at, attempts '
        'FROM sync_outbox ORDER BY created_at',
      )
      .map((row) => Map<String, Object?>.from(row))
      .toList();

  void acknowledgeOutbox(String id) =>
      db.execute('DELETE FROM sync_outbox WHERE id = ?', [id]);

  void recordConflict({
    required String id,
    required String entityId,
    required List<int> local,
    required List<int> remote,
  }) {
    db.execute(
      'INSERT OR REPLACE INTO conflict_records '
      '(id, entity_id, local_version, remote_version, detected_at) VALUES (?, ?, ?, ?, ?)',
      [id, entityId, local, remote, DateTime.now().toUtc().toIso8601String()],
    );
  }

  String encodeMetadata(Map<String, Object?> value) => jsonEncode(value);
}

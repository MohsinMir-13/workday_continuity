import '../data/encrypted_database.dart';
import 'relay_crypto.dart';

/// Persists workspace key sets (inside the SQLCipher database) and the small
/// bookkeeping the relay needs: what was already uploaded, where the pull
/// cursor is, and which revoked devices still have to be removed on the server.
class RelayKeyStore {
  RelayKeyStore(this._database);

  final EncryptedDatabase _database;

  WorkspaceKeys? load(String workspaceId) {
    final meta = _database.db.select(
      'SELECT index_key FROM relay_key_meta WHERE workspace_id = ?',
      [workspaceId],
    );
    if (meta.isEmpty) return null;
    final epochs = <String, Object?>{};
    for (final row in _database.db.select(
      'SELECT epoch, key FROM relay_keys WHERE workspace_id = ?',
      [workspaceId],
    )) {
      epochs['${row['epoch']}'] = row['key'];
    }
    return WorkspaceKeys.fromJson(workspaceId, {
      'indexKey': meta.first['index_key'],
      'epochs': epochs,
    });
  }

  bool hasKeys(String workspaceId) => _database.db.select(
    'SELECT 1 FROM relay_key_meta WHERE workspace_id = ?',
    [workspaceId],
  ).isNotEmpty;

  /// Creates a key set for the workspace unless one exists.
  WorkspaceKeys enable(String workspaceId) {
    final existing = load(workspaceId);
    if (existing != null) return existing;
    final keys = WorkspaceKeys.generate(workspaceId);
    save(keys);
    return keys;
  }

  /// Replaces the stored set. If the index key changed, what was uploaded under
  /// the old pseudonyms is forgotten so everything is uploaded again.
  void save(WorkspaceKeys keys) {
    final json = keys.toJson();
    _database.transaction(() {
      final old = _database.db.select(
        'SELECT index_key FROM relay_key_meta WHERE workspace_id = ?',
        [keys.workspaceId],
      );
      if (old.isNotEmpty && old.first['index_key'] != json['indexKey']) {
        _resetUploads(keys.workspaceId);
        // What was uploaded under the old pseudonyms is unreadable to members
        // now; remember the old key so the next relay sync removes it.
        _database.db.execute(
          'INSERT OR IGNORE INTO relay_stale_index(workspace_id, index_key) VALUES (?, ?)',
          [keys.workspaceId, old.first['index_key']],
        );
      }
      _database.db.execute(
        'INSERT INTO relay_key_meta(workspace_id, index_key) VALUES (?, ?) '
        'ON CONFLICT(workspace_id) DO UPDATE SET index_key = excluded.index_key',
        [keys.workspaceId, json['indexKey']],
      );
      _database.db.execute('DELETE FROM relay_keys WHERE workspace_id = ?', [
        keys.workspaceId,
      ]);
      for (final e in (json['epochs']! as Map<String, Object?>).entries) {
        _database.db.execute(
          'INSERT INTO relay_keys(workspace_id, epoch, key) VALUES (?, ?, ?)',
          [keys.workspaceId, int.parse(e.key), e.value],
        );
      }
    });
  }

  void _resetUploads(String workspaceId) {
    _database.db.execute('DELETE FROM relay_pushed WHERE workspace_id = ?', [
      workspaceId,
    ]);
    _database.db.execute('DELETE FROM relay_blobs WHERE workspace_id = ?', [
      workspaceId,
    ]);
    _database.deleteSetting('relay.cursor.$workspaceId');
  }

  /// Index keys this device used before; entries under them should go.
  List<List<int>> staleIndexKeys(String workspaceId) => [
    for (final row in _database.db.select(
      'SELECT index_key FROM relay_stale_index WHERE workspace_id = ?',
      [workspaceId],
    ))
      b64uDecode(row['index_key'] as String)!,
  ];

  void clearStaleIndex(
    String workspaceId,
    List<int> indexKey,
  ) => _database.db.execute(
    'DELETE FROM relay_stale_index WHERE workspace_id = ? AND index_key = ?',
    [workspaceId, b64uEncode(indexKey)],
  );

  /// Merges a key set received from a trusted member. Returns true if ours changed.
  bool merge(String workspaceId, WorkspaceKeys incoming) {
    final mine = load(workspaceId);
    if (mine == null) {
      save(incoming);
      return true;
    }
    final merged = mine.merged(incoming);
    if (merged.sameAs(mine)) return false;
    save(merged);
    return true;
  }

  /// A device was revoked: start a new key epoch that only the remaining
  /// members will receive, and remember to remove the device on the server.
  void onDeviceRevoked(String deviceId, Iterable<String> workspaceIds) {
    for (final workspaceId in workspaceIds) {
      final keys = load(workspaceId);
      if (keys == null) continue;
      keys.rotate();
      _database.transaction(() {
        save(keys);
        _database.db.execute(
          'INSERT OR IGNORE INTO relay_pending_removals(workspace_id, device_id) VALUES (?, ?)',
          [workspaceId, deviceId],
        );
      });
    }
  }

  List<String> pendingRemovals(String workspaceId) => _database.db
      .select(
        'SELECT device_id FROM relay_pending_removals WHERE workspace_id = ?',
        [workspaceId],
      )
      .map((r) => r['device_id'] as String)
      .toList();

  void clearRemoval(
    String workspaceId,
    String deviceId,
  ) => _database.db.execute(
    'DELETE FROM relay_pending_removals WHERE workspace_id = ? AND device_id = ?',
    [workspaceId, deviceId],
  );

  // ---- upload bookkeeping -------------------------------------------------

  Map<String, String> pushedDigests(String workspaceId) => {
    for (final r in _database.db.select(
      'SELECT item_id, digest FROM relay_pushed WHERE workspace_id = ?',
      [workspaceId],
    ))
      r['item_id'] as String: r['digest'] as String,
  };

  void markPushed(
    String workspaceId,
    String itemId,
    String digest,
  ) => _database.db.execute(
    'INSERT INTO relay_pushed(workspace_id, item_id, digest) VALUES (?, ?, ?) '
    'ON CONFLICT(workspace_id, item_id) DO UPDATE SET digest = excluded.digest',
    [workspaceId, itemId, digest],
  );

  void markDirty(String workspaceId, String itemId) => _database.db.execute(
    'DELETE FROM relay_pushed WHERE workspace_id = ? AND item_id = ?',
    [workspaceId, itemId],
  );

  bool blobUploaded(
    String workspaceId,
    String attachmentId,
  ) => _database.db.select(
    'SELECT 1 FROM relay_blobs WHERE workspace_id = ? AND attachment_id = ?',
    [workspaceId, attachmentId],
  ).isNotEmpty;

  void markBlobUploaded(
    String workspaceId,
    String attachmentId,
  ) => _database.db.execute(
    'INSERT OR IGNORE INTO relay_blobs(workspace_id, attachment_id) VALUES (?, ?)',
    [workspaceId, attachmentId],
  );

  int cursor(String workspaceId) =>
      int.tryParse(_database.setting('relay.cursor.$workspaceId') ?? '') ?? 0;

  void setCursor(String workspaceId, int value) =>
      _database.putSetting('relay.cursor.$workspaceId', '$value');
}

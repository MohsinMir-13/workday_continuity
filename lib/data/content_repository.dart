import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as hash;
import 'package:flutter/foundation.dart';
import 'package:uuid/uuid.dart';

import '../domain/content_item.dart';
import '../domain/hlc.dart';
import '../domain/workspace_models.dart';
import 'encrypted_database.dart';

const int kMaxAttachmentBytes = 20 * 1024 * 1024;

enum ItemOrder { updatedDesc, dueAsc, createdDesc, titleAsc }

class ItemQuery {
  const ItemQuery({
    required this.workspaceId,
    this.kinds,
    this.category,
    this.states,
    this.excludeStates,
    this.tag,
    this.text,
    this.parentId,
    this.includeDeleted = false,
    this.onlyDeleted = false,
    this.dueFrom,
    this.dueBefore,
    this.hasDue,
    this.limit,
    this.offset = 0,
    this.order = ItemOrder.updatedDesc,
  });

  final String workspaceId;
  final Set<ContentKind>? kinds;

  /// Matches the category and all of its subcategories.
  final String? category;
  final Set<TaskState>? states;
  final Set<TaskState>? excludeStates;
  final String? tag;
  final String? text;
  final String? parentId;
  final bool includeDeleted;
  final bool onlyDeleted;
  final DateTime? dueFrom;
  final DateTime? dueBefore;
  final bool? hasDue;
  final int? limit;
  final int offset;
  final ItemOrder order;
}

class MergeOutcome {
  const MergeOutcome({
    required this.created,
    required this.changed,
    required this.conflicts,
  });
  final bool created;
  final bool changed;
  final int conflicts;
}

class AttachmentMeta {
  const AttachmentMeta({
    required this.id,
    required this.workspaceId,
    required this.name,
    required this.mime,
    required this.size,
    required this.sha256,
  });
  final String id;
  final String workspaceId;
  final String name;
  final String mime;
  final int size;
  final String sha256;

  Map<String, Object?> toJson() => {
    'id': id,
    'ws': workspaceId,
    'name': name,
    'mime': mime,
    'size': size,
    'sha256': sha256,
  };

  factory AttachmentMeta.fromJson(Object? json) {
    if (json is! Map) throw const FormatException('Attachment is malformed.');
    final id = json['id'];
    final ws = json['ws'];
    final name = json['name'];
    final mime = json['mime'];
    final size = json['size'];
    final digest = json['sha256'];
    if (id is! String ||
        ws is! String ||
        name is! String ||
        mime is! String ||
        size is! int ||
        digest is! String ||
        !isValidEntityId(id) ||
        !isValidEntityId(ws) ||
        size <= 0 ||
        size > kMaxAttachmentBytes ||
        !RegExp(r'^[0-9a-f]{64}$').hasMatch(digest)) {
      throw const FormatException('Attachment metadata is invalid.');
    }
    return AttachmentMeta(
      id: id,
      workspaceId: ws,
      name: _cleanFileName(name),
      mime: _cleanMime(mime),
      size: size,
      sha256: digest,
    );
  }
}

class StoredConflict {
  const StoredConflict({
    required this.id,
    required this.workspaceId,
    required this.itemId,
    required this.field,
    required this.kept,
    required this.discarded,
    required this.detectedAt,
  });
  final String id;
  final String workspaceId;
  final String itemId;
  final String field;
  final Object? kept;
  final Object? discarded;
  final DateTime detectedAt;
}

/// All reads and writes of replicated content. Every mutation goes through
/// [ContentItem] so each change carries a logical timestamp and version
/// vector and can be merged on any other device.
class ContentRepository {
  ContentRepository(this._database, {required this.deviceId, HlcClock? clock})
    : _clock = clock ?? HlcClock(deviceId);

  final EncryptedDatabase _database;
  final String deviceId;
  final HlcClock _clock;
  static const Uuid _uuid = Uuid();

  /// Incremented after every committed change; UI listens to rebuild.
  final ValueNotifier<int> revision = ValueNotifier<int>(0);

  void _bump() => revision.value++;

  static String newId() => _uuid.v4();

  // ---- workspaces and membership --------------------------------------

  List<Workspace> workspaces({String? profileId}) {
    final rows = _database.db.select(
      'SELECT id, name, mode, created_at, profile_id FROM workspaces '
      "WHERE mode = 'shared' OR profile_id IS NULL OR profile_id = ? "
      'ORDER BY created_at',
      [profileId ?? ''],
    );
    return rows.map(_workspaceFromRow).toList();
  }

  Workspace? workspace(String id) {
    final rows = _database.db.select(
      'SELECT id, name, mode, created_at, profile_id FROM workspaces WHERE id = ?',
      [id],
    );
    return rows.isEmpty ? null : _workspaceFromRow(rows.first);
  }

  Workspace _workspaceFromRow(Map<String, Object?> row) => Workspace(
    id: row['id'] as String,
    name: row['name'] as String,
    mode: row['mode'] == 'shared'
        ? WorkspaceMode.shared
        : WorkspaceMode.personal,
    createdAt: DateTime.parse(row['created_at'] as String),
    profileId: row['profile_id'] as String?,
  );

  /// Creates the workspace (seeding default categories) if it is missing.
  Workspace ensureWorkspace({
    required String id,
    required String name,
    required WorkspaceMode mode,
    String? profileId,
  }) {
    if (!isValidEntityId(id)) throw ArgumentError.value(id, 'id');
    final existing = workspace(id);
    if (existing != null) return existing;
    _database.transaction(() {
      _database.db.execute(
        'INSERT INTO workspaces(id, name, mode, created_at, profile_id) '
        'VALUES (?, ?, ?, ?, ?)',
        [
          id,
          _cleanLabel(name, 'Workspace'),
          mode.name,
          DateTime.now().toUtc().toIso8601String(),
          profileId,
        ],
      );
      for (final path in kDefaultCategories) {
        _database.db.execute(
          'INSERT OR IGNORE INTO categories(workspace_id, path) VALUES (?, ?)',
          [id, path],
        );
      }
    });
    _bump();
    return workspace(id)!;
  }

  void renameWorkspace(String id, String name) {
    _database.db.execute('UPDATE workspaces SET name = ? WHERE id = ?', [
      _cleanLabel(name, 'Workspace'),
      id,
    ]);
    _bump();
  }

  void addMember(String workspaceId, String memberDeviceId) {
    _database.db.execute(
      'INSERT OR IGNORE INTO workspace_members(workspace_id, device_id, added_at) '
      'VALUES (?, ?, ?)',
      [workspaceId, memberDeviceId, DateTime.now().toUtc().toIso8601String()],
    );
    _bump();
  }

  void removeMember(String workspaceId, String memberDeviceId) {
    _database.db.execute(
      'DELETE FROM workspace_members WHERE workspace_id = ? AND device_id = ?',
      [workspaceId, memberDeviceId],
    );
    _bump();
  }

  void removeDeviceEverywhere(String memberDeviceId) {
    _database.db.execute('DELETE FROM workspace_members WHERE device_id = ?', [
      memberDeviceId,
    ]);
    _bump();
  }

  /// A member must also still be a trusted (non-revoked) device.
  bool isMember(String workspaceId, String memberDeviceId) {
    if (_database.activeTrustedDevice(memberDeviceId) == null) return false;
    return _database.db.select(
      'SELECT 1 FROM workspace_members WHERE workspace_id = ? AND device_id = ?',
      [workspaceId, memberDeviceId],
    ).isNotEmpty;
  }

  List<String> memberIds(String workspaceId) => _database.db
      .select(
        'SELECT device_id FROM workspace_members WHERE workspace_id = ? ORDER BY added_at',
        [workspaceId],
      )
      .map((r) => r['device_id'] as String)
      .toList();

  // ---- items -----------------------------------------------------------

  ContentItem create({
    String? id,
    required String workspaceId,
    required ContentKind kind,
    String title = '',
    String body = '',
    String category = kDefaultCategory,
    List<String> tags = const [],
    TaskState state = TaskState.inbox,
    Priority priority = Priority.normal,
    DateTime? dueAt,
    String? url,
    String? parentId,
    List<String> attachmentIds = const [],
  }) {
    final item = ContentItem.create(
      id: id ?? newId(),
      workspaceId: workspaceId,
      stamp: _clock.tick(),
      kind: kind,
      title: title,
      body: body,
      category: category,
      tags: tags,
      state: state,
      priority: priority,
      dueAt: dueAt,
      url: url,
      parentId: parentId,
      attachmentIds: attachmentIds,
    );
    _database.transaction(() => _upsert(item));
    _bump();
    return item;
  }

  ContentItem? get(String id) {
    final rows = _database.db.select(
      'SELECT state_json FROM items WHERE id = ?',
      [id],
    );
    if (rows.isEmpty) return null;
    return _decodeRow(rows.first);
  }

  /// Applies local field edits. Values for `dueAt`/`completedAt` may be passed
  /// as [DateTime] and are converted to epoch milliseconds.
  ContentItem update(String id, Map<String, Object?> changes) {
    final current = get(id);
    if (current == null) throw StateError('Item no longer exists.');
    final normalized = <String, Object?>{
      for (final entry in changes.entries)
        entry.key: entry.value is DateTime
            ? (entry.value as DateTime).toUtc().millisecondsSinceEpoch
            : entry.value,
    };
    final edited = current.edit(normalized, stamp: _clock.tick());
    if (!identical(edited, current)) {
      _database.transaction(() => _upsert(edited));
      _bump();
    }
    return edited;
  }

  ContentItem setState(String id, TaskState state) => update(id, {
    'state': state.name,
    'completedAt': state == TaskState.done
        ? DateTime.now().toUtc().millisecondsSinceEpoch
        : null,
  });

  /// Turns an item into another kind (idea → task, website → reference...).
  ContentItem convert(String id, ContentKind kind) =>
      update(id, {'kind': kind.name});

  ContentItem softDelete(String id) => update(id, {'deleted': true});
  ContentItem restore(String id) => update(id, {'deleted': false});

  /// Blanks the content of a deleted item while keeping its tombstone, so the
  /// erasure replicates to other devices. Rows are physically overwritten
  /// (`secure_delete` is on); attachments only referenced here are removed.
  void eraseDeleted(String id) {
    final item = get(id);
    if (item == null || !item.deleted) return;
    update(id, {
      'title': '',
      'body': '',
      'url': null,
      'tags': <String>[],
      'attachmentIds': <String>[],
    });
    for (final attachmentId in item.attachmentIds) {
      if (!_attachmentReferencedElsewhere(attachmentId, except: id)) {
        _database.db.execute('DELETE FROM attachments WHERE id = ?', [
          attachmentId,
        ]);
      }
    }
  }

  bool _attachmentReferencedElsewhere(
    String attachmentId, {
    required String except,
  }) {
    final rows = _database.db.select(
      'SELECT id, state_json FROM items WHERE id != ? AND state_json LIKE ?',
      [except, '%$attachmentId%'],
    );
    for (final row in rows) {
      final other = _decodeRow(row);
      if (other != null && other.attachmentIds.contains(attachmentId))
        return true;
    }
    return false;
  }

  List<ContentItem> query(ItemQuery q) {
    final (where, args) = _where(q);
    final order = switch (q.order) {
      ItemOrder.updatedDesc => 'updated_ms DESC',
      ItemOrder.dueAsc => '(due_at IS NULL), due_at ASC, updated_ms DESC',
      ItemOrder.createdDesc => 'created_ms DESC',
      ItemOrder.titleAsc => 'title COLLATE NOCASE ASC',
    };
    final sql = StringBuffer(
      'SELECT state_json FROM items WHERE $where ORDER BY $order',
    );
    if (q.limit != null) {
      sql.write(' LIMIT ? OFFSET ?');
      args.addAll([q.limit, q.offset]);
    }
    final result = <ContentItem>[];
    for (final row in _database.db.select(sql.toString(), args)) {
      final item = _decodeRow(row);
      if (item != null) result.add(item);
    }
    return result;
  }

  int count(ItemQuery q) {
    final (where, args) = _where(q);
    final rows = _database.db.select(
      'SELECT count(*) AS n FROM items WHERE $where',
      args,
    );
    return rows.first['n'] as int;
  }

  (String, List<Object?>) _where(ItemQuery q) {
    final clauses = <String>['workspace_id = ?'];
    final args = <Object?>[q.workspaceId];
    if (q.onlyDeleted) {
      // Trash shows what can be restored; erased tombstones are hidden.
      clauses.add("deleted = 1 AND search <> ''");
    } else if (!q.includeDeleted) {
      clauses.add('deleted = 0');
    }
    final kinds = q.kinds;
    if (kinds != null && kinds.isNotEmpty) {
      clauses.add('kind IN (${List.filled(kinds.length, '?').join(',')})');
      args.addAll(kinds.map((k) => k.name));
    }
    final category = q.category;
    if (category != null && category.isNotEmpty) {
      clauses.add("(category = ? OR category LIKE ? ESCAPE '\\')");
      args.addAll([category, '${_likeEscape(category)}/%']);
    }
    final states = q.states;
    if (states != null && states.isNotEmpty) {
      clauses.add(
        'item_state IN (${List.filled(states.length, '?').join(',')})',
      );
      args.addAll(states.map((s) => s.name));
    }
    final excluded = q.excludeStates;
    if (excluded != null && excluded.isNotEmpty) {
      clauses.add(
        'item_state NOT IN (${List.filled(excluded.length, '?').join(',')})',
      );
      args.addAll(excluded.map((s) => s.name));
    }
    final tag = q.tag;
    if (tag != null && tag.isNotEmpty) {
      clauses.add("tags LIKE ? ESCAPE '\\'");
      args.add('%,${_likeEscape(tag.toLowerCase())},%');
    }
    final parent = q.parentId;
    if (parent != null) {
      clauses.add('parent_id = ?');
      args.add(parent);
    }
    if (q.hasDue == true) clauses.add('due_at IS NOT NULL');
    if (q.hasDue == false) clauses.add('due_at IS NULL');
    if (q.dueFrom != null) {
      clauses.add('due_at >= ?');
      args.add(q.dueFrom!.toUtc().millisecondsSinceEpoch);
    }
    if (q.dueBefore != null) {
      clauses.add('due_at < ?');
      args.add(q.dueBefore!.toUtc().millisecondsSinceEpoch);
    }
    final text = q.text?.trim().toLowerCase();
    if (text != null && text.isNotEmpty) {
      for (final term in text.split(RegExp(r'\s+'))) {
        clauses.add("search LIKE ? ESCAPE '\\'");
        args.add('%${_likeEscape(term)}%');
      }
    }
    return (clauses.join(' AND '), args);
  }

  ContentItem? _decodeRow(Map<String, Object?> row) {
    try {
      return ContentItem.decode(row['state_json'] as String);
    } on FormatException {
      return null; // Skip a damaged row rather than crash the whole list.
    }
  }

  void _upsert(ContentItem item) {
    final tagsColumn = item.tags.isEmpty
        ? ','
        : ',${item.tags.map((t) => t.toLowerCase()).join(',')},';
    _database.db.execute(
      'INSERT OR REPLACE INTO items('
      'id, workspace_id, state_json, digest, kind, category, item_state, priority, '
      'due_at, parent_id, title, tags, deleted, created_ms, updated_ms, search) '
      'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
      [
        item.id,
        item.workspaceId,
        item.encode(),
        item.digest,
        item.kind.name,
        item.category,
        item.state.name,
        item.priority.index,
        item.raw('dueAt'),
        item.parentId,
        item.displayTitle,
        tagsColumn,
        item.deleted ? 1 : 0,
        item.createdAtMs,
        item.updatedAtMs,
        // Empty only for erased tombstones (a category is always present
        // otherwise), so queries can leave them out.
        item.isErased ? '' : item.searchText,
      ],
    );
  }

  // ---- categories and tags --------------------------------------------

  List<String> categories(String workspaceId) {
    final all = <String>{};
    void addWithParents(String path) {
      final parts = path.split('/');
      for (var i = 1; i <= parts.length; i++) {
        all.add(parts.take(i).join('/'));
      }
    }

    for (final row in _database.db.select(
      'SELECT path FROM categories WHERE workspace_id = ?',
      [workspaceId],
    )) {
      addWithParents(row['path'] as String);
    }
    for (final row in _database.db.select(
      'SELECT DISTINCT category FROM items WHERE workspace_id = ? AND deleted = 0',
      [workspaceId],
    )) {
      final category = row['category'] as String;
      if (category != kDefaultCategory) addWithParents(category);
    }
    all.removeAll(_hiddenCategories(workspaceId));
    return all.toList()
      ..sort((a, b) => a.toLowerCase().compareTo(b.toLowerCase()));
  }

  // Categories the user removed from the list. Items may still use them, so
  // without this they would reappear at once. Local to this device.
  String _hiddenKey(String workspaceId) => 'hidden_categories:$workspaceId';

  Set<String> _hiddenCategories(String workspaceId) {
    final raw = _database.setting(_hiddenKey(workspaceId));
    if (raw == null) return <String>{};
    return {for (final p in jsonDecode(raw) as List) p as String};
  }

  void _setHidden(String workspaceId, String path, bool hidden) {
    final set = _hiddenCategories(workspaceId);
    final changed = hidden ? set.add(path) : set.remove(path);
    if (changed) {
      _database.putSetting(_hiddenKey(workspaceId), jsonEncode(set.toList()));
    }
  }

  String addCategory(String workspaceId, String path) {
    final normalized = normalizeField('category', path) as String;
    _database.db.execute(
      'INSERT OR IGNORE INTO categories(workspace_id, path) VALUES (?, ?)',
      [workspaceId, normalized],
    );
    _setHidden(workspaceId, normalized, false);
    _bump();
    return normalized;
  }

  /// Renames a category and moves every item (and subcategory) under it.
  int renameCategory(String workspaceId, String from, String to) {
    final target = normalizeField('category', to) as String;
    var moved = 0;
    final affected = query(
      ItemQuery(workspaceId: workspaceId, category: from, includeDeleted: true),
    );
    _database.transaction(() {
      for (final item in affected) {
        final suffix = item.category.substring(from.length);
        final edited = item.edit({
          'category': '$target$suffix',
        }, stamp: _clock.tick());
        if (!identical(edited, item)) {
          _upsert(edited);
          moved++;
        }
      }
      final rows = _database.db.select(
        "SELECT path FROM categories WHERE workspace_id = ? AND (path = ? OR path LIKE ? ESCAPE '\\')",
        [workspaceId, from, '${_likeEscape(from)}/%'],
      );
      for (final row in rows) {
        final path = row['path'] as String;
        _database.db.execute(
          'DELETE FROM categories WHERE workspace_id = ? AND path = ?',
          [workspaceId, path],
        );
        _database.db.execute(
          'INSERT OR IGNORE INTO categories(workspace_id, path) VALUES (?, ?)',
          [workspaceId, '$target${path.substring(from.length)}'],
        );
      }
      _setHidden(workspaceId, target, false);
    });
    _bump();
    return moved;
  }

  /// Forgets a user-defined category. Items keep their category path.
  void removeCategory(String workspaceId, String path) {
    _database.db.execute(
      'DELETE FROM categories WHERE workspace_id = ? AND path = ?',
      [workspaceId, path],
    );
    _setHidden(workspaceId, path, true);
    _bump();
  }

  Map<String, int> tagCounts(String workspaceId) {
    final counts = <String, int>{};
    for (final row in _database.db.select(
      'SELECT tags FROM items WHERE workspace_id = ? AND deleted = 0',
      [workspaceId],
    )) {
      for (final tag in (row['tags'] as String).split(',')) {
        if (tag.isNotEmpty) counts[tag] = (counts[tag] ?? 0) + 1;
      }
    }
    return counts;
  }

  List<ContentItem> projects(String workspaceId) => query(
    ItemQuery(
      workspaceId: workspaceId,
      kinds: {ContentKind.project},
      order: ItemOrder.titleAsc,
    ),
  );

  // ---- replication -----------------------------------------------------

  /// Digest per item id, used by sync to find what differs between devices.
  List<(String, String)> manifestPage(
    String workspaceId, {
    String? after,
    int limit = 2000,
  }) {
    final rows = _database.db.select(
      'SELECT id, digest FROM items WHERE workspace_id = ? AND id > ? '
      'ORDER BY id LIMIT ?',
      [workspaceId, after ?? '', limit],
    );
    return rows.map((r) => (r['id'] as String, r['digest'] as String)).toList();
  }

  Map<String, String> manifest(String workspaceId) {
    final result = <String, String>{};
    String? after;
    while (true) {
      final page = manifestPage(workspaceId, after: after);
      for (final (id, digest) in page) {
        result[id] = digest;
      }
      if (page.length < 2000) return result;
      after = page.last.$1;
    }
  }

  List<ContentItem> itemsByIds(String workspaceId, Iterable<String> ids) {
    final result = <ContentItem>[];
    for (final id in ids) {
      final item = get(id);
      if (item != null && item.workspaceId == workspaceId) result.add(item);
    }
    return result;
  }

  /// Merges an item received from another device or a backup.
  MergeOutcome applyRemote(ContentItem remote) {
    for (final name in remote.fieldNames) {
      _clock.observe(remote.register(name)!.stamp);
    }
    final outcome = _database.transaction(() {
      final local = get(remote.id);
      if (local == null) {
        _upsert(remote);
        return const MergeOutcome(created: true, changed: true, conflicts: 0);
      }
      if (local.workspaceId != remote.workspaceId) {
        throw const FormatException(
          'Item id belongs to a different workspace.',
        );
      }
      final merged = ContentItem.merge(local, remote);
      if (merged.changed) _upsert(merged.item);
      for (final conflict in merged.conflicts) {
        _database.db.execute(
          'INSERT OR IGNORE INTO field_conflicts('
          'id, workspace_id, item_id, field, kept_json, discarded_json, '
          'discarded_stamp, detected_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?)',
          [
            '${conflict.itemId}:${conflict.field}:${conflict.discardedStamp}',
            conflict.workspaceId,
            conflict.itemId,
            conflict.field,
            jsonEncode(conflict.keptValue),
            jsonEncode(conflict.discardedValue),
            conflict.discardedStamp,
            DateTime.now().toUtc().toIso8601String(),
          ],
        );
      }
      if (merged.changed) _pruneStaleConflicts(merged.item);
      return MergeOutcome(
        created: false,
        changed: merged.changed,
        conflicts: merged.conflicts.length,
      );
    });
    if (outcome.changed) _bump();
    return outcome;
  }

  /// Drops conflicts that another device already resolved.
  void _pruneStaleConflicts(ContentItem item) {
    final rows = _database.db.select(
      'SELECT id, field, kept_json FROM field_conflicts WHERE item_id = ?',
      [item.id],
    );
    for (final row in rows) {
      final field = row['field'] as String;
      if (jsonEncode(item.raw(field)) != row['kept_json']) {
        _database.db.execute('DELETE FROM field_conflicts WHERE id = ?', [
          row['id'],
        ]);
      }
    }
  }

  // ---- conflicts -------------------------------------------------------

  List<StoredConflict> conflicts({String? workspaceId, String? itemId}) {
    final clauses = <String>[];
    final args = <Object?>[];
    if (workspaceId != null) {
      clauses.add('workspace_id = ?');
      args.add(workspaceId);
    }
    if (itemId != null) {
      clauses.add('item_id = ?');
      args.add(itemId);
    }
    final where = clauses.isEmpty ? '' : 'WHERE ${clauses.join(' AND ')}';
    return _database.db
        .select(
          'SELECT id, workspace_id, item_id, field, kept_json, discarded_json, '
          'detected_at FROM field_conflicts $where ORDER BY detected_at',
          args,
        )
        .map(
          (r) => StoredConflict(
            id: r['id'] as String,
            workspaceId: r['workspace_id'] as String,
            itemId: r['item_id'] as String,
            field: r['field'] as String,
            kept: jsonDecode(r['kept_json'] as String),
            discarded: jsonDecode(r['discarded_json'] as String),
            detectedAt: DateTime.parse(r['detected_at'] as String),
          ),
        )
        .toList();
  }

  /// Resolves a conflict. Choosing the other version writes it as a new local
  /// edit that supersedes both originals on every device.
  void resolveConflict(String conflictId, {required bool useOtherVersion}) {
    final rows = _database.db.select(
      'SELECT item_id, field, discarded_json FROM field_conflicts WHERE id = ?',
      [conflictId],
    );
    if (rows.isEmpty) return;
    final itemId = rows.first['item_id'] as String;
    final field = rows.first['field'] as String;
    if (useOtherVersion) {
      update(itemId, {
        field: jsonDecode(rows.first['discarded_json'] as String),
      });
    }
    _database.db.execute(
      'DELETE FROM field_conflicts WHERE item_id = ? AND field = ?',
      [itemId, field],
    );
    _bump();
  }

  // ---- attachments -----------------------------------------------------

  AttachmentMeta addAttachment({
    String? id,
    required String workspaceId,
    required String name,
    required String mime,
    required List<int> bytes,
  }) {
    if (bytes.isEmpty || bytes.length > kMaxAttachmentBytes) {
      throw FormatException(
        'Attachments must be between 1 byte and ${kMaxAttachmentBytes ~/ (1024 * 1024)} MB.',
      );
    }
    final meta = AttachmentMeta(
      id: id ?? newId(),
      workspaceId: workspaceId,
      name: _cleanFileName(name),
      mime: _cleanMime(mime),
      size: bytes.length,
      sha256: hash.sha256.convert(bytes).toString(),
    );
    _insertAttachment(meta, bytes);
    return meta;
  }

  /// Stores an attachment received from a peer after verifying size and hash.
  bool importAttachment(AttachmentMeta meta, List<int> bytes) {
    if (bytes.length != meta.size ||
        hash.sha256.convert(bytes).toString() != meta.sha256) {
      throw const FormatException('Attachment failed its integrity check.');
    }
    if (attachmentMeta(meta.id) != null) return false;
    _insertAttachment(meta, bytes);
    return true;
  }

  void _insertAttachment(AttachmentMeta meta, List<int> bytes) {
    _database.db.execute(
      'INSERT OR IGNORE INTO attachments('
      'id, workspace_id, name, mime, size, sha256, data, created_at) '
      'VALUES (?, ?, ?, ?, ?, ?, ?, ?)',
      [
        meta.id,
        meta.workspaceId,
        meta.name,
        meta.mime,
        meta.size,
        meta.sha256,
        Uint8List.fromList(bytes),
        DateTime.now().toUtc().toIso8601String(),
      ],
    );
    _bump();
  }

  AttachmentMeta? attachmentMeta(String id) {
    final rows = _database.db.select(
      'SELECT id, workspace_id, name, mime, size, sha256 FROM attachments WHERE id = ?',
      [id],
    );
    if (rows.isEmpty) return null;
    final r = rows.first;
    return AttachmentMeta(
      id: r['id'] as String,
      workspaceId: r['workspace_id'] as String,
      name: r['name'] as String,
      mime: r['mime'] as String,
      size: r['size'] as int,
      sha256: r['sha256'] as String,
    );
  }

  Uint8List? attachmentBytes(String id) {
    final rows = _database.db.select(
      'SELECT data FROM attachments WHERE id = ?',
      [id],
    );
    if (rows.isEmpty) return null;
    final data = rows.first['data'];
    return data is Uint8List
        ? data
        : Uint8List.fromList((data as List).cast<int>());
  }

  /// Attachment ids referenced by live items of the workspace.
  Set<String> referencedAttachmentIds(String workspaceId) {
    final ids = <String>{};
    for (final row in _database.db.select(
      'SELECT state_json FROM items WHERE workspace_id = ? AND deleted = 0',
      [workspaceId],
    )) {
      final item = _decodeRow(row);
      if (item != null) ids.addAll(item.attachmentIds);
    }
    return ids;
  }

  List<String> missingAttachmentIds(String workspaceId) =>
      referencedAttachmentIds(
        workspaceId,
      ).where((id) => attachmentMeta(id) == null).toList();

  List<AttachmentMeta> attachmentsForWorkspace(String workspaceId) => _database
      .db
      .select(
        'SELECT id FROM attachments WHERE workspace_id = ? ORDER BY created_at',
        [workspaceId],
      )
      .map((r) => attachmentMeta(r['id'] as String)!)
      .toList();
}

String _likeEscape(String value) =>
    value.replaceAll(r'\', r'\\').replaceAll('%', r'\%').replaceAll('_', r'\_');

String _cleanFileName(String name) {
  final cleaned = name.replaceAll(RegExp(r'[\\/\u0000-\u001f]'), '_').trim();
  if (cleaned.isEmpty) return 'attachment';
  return cleaned.length > 200 ? cleaned.substring(0, 200) : cleaned;
}

String _cleanMime(String mime) {
  final cleaned = mime.trim().toLowerCase();
  return RegExp(r'^[a-z0-9.+\-]+/[a-z0-9.+\-]+$').hasMatch(cleaned) &&
          cleaned.length <= 100
      ? cleaned
      : 'application/octet-stream';
}

String _cleanLabel(String value, String fallback) {
  final cleaned = value.replaceAll(RegExp(r'[\u0000-\u001f]'), ' ').trim();
  if (cleaned.isEmpty) return fallback;
  return cleaned.length > 80 ? cleaned.substring(0, 80) : cleaned;
}

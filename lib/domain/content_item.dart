import 'dart:convert';

import 'package:crypto/crypto.dart' as hash;

import 'hlc.dart';

/// Everything the app can capture. A [project] groups other items through
/// [ContentItem.parentId].
enum ContentKind {
  task,
  note,
  grocery,
  idea,
  bookmark,
  document,
  voiceNote,
  reminder,
  dailyLog,
  project,
}

enum TaskState { inbox, pending, inProgress, done, archived }

enum Priority { low, normal, high, urgent }

const String kDefaultCategory = 'Unsorted';

/// Fields whose concurrent edits must never be silently discarded.
const Set<String> kTextFields = {'title', 'body'};

const Set<String> kFieldNames = {
  'title',
  'body',
  'kind',
  'category',
  'tags',
  'state',
  'priority',
  'dueAt',
  'completedAt',
  'url',
  'parentId',
  'attachmentIds',
  'deleted',
};

const int kMaxTitleLength = 500;
const int kMaxBodyLength = 100000;
const int kMaxCategoryLength = 200;
const int kMaxTags = 50;
const int kMaxTagLength = 64;
const int kMaxUrlLength = 4096;
const int kMaxAttachmentsPerItem = 20;
final RegExp _idPattern = RegExp(r'^[A-Za-z0-9_\-]{1,128}$');

bool isValidEntityId(String value) => _idPattern.hasMatch(value);

/// One last-writer-wins register inside an item. [seq] is the author
/// device's per-item edit counter (a "dot"), used to tell causally ordered
/// edits from concurrent ones.
class FieldValue {
  const FieldValue(this.value, this.stamp, this.seq);
  final Object? value;
  final Hlc stamp;
  final int seq;

  Map<String, Object?> toJson() => {'v': value, 'h': stamp.encode(), 's': seq};
}

/// A field where two devices edited concurrently and automatic merging was
/// not safe. The newer value is kept; the other one is preserved here until
/// the user resolves it.
class FieldConflict {
  const FieldConflict({
    required this.itemId,
    required this.workspaceId,
    required this.field,
    required this.keptValue,
    required this.discardedValue,
    required this.discardedStamp,
  });
  final String itemId;
  final String workspaceId;
  final String field;
  final Object? keptValue;
  final Object? discardedValue;
  final String discardedStamp;
}

class MergeResult {
  const MergeResult(this.item, this.conflicts, {required this.changed});
  final ContentItem item;
  final List<FieldConflict> conflicts;
  final bool changed;
}

/// Replicated content item (a state-based CRDT: per-field LWW registers plus
/// a per-item version vector).
///
/// Merge rules, per field:
///  * if one side has already seen the other side's write, the later write wins;
///  * otherwise the writes were concurrent and the highest [Hlc] wins;
///  * concurrent edits of a text field that disagree are also recorded as a
///    [FieldConflict] so neither version is lost.
/// Merging is commutative, associative and idempotent, so devices converge
/// regardless of sync order or repetition.
class ContentItem {
  ContentItem._({
    required this.id,
    required this.workspaceId,
    required this.createdAtMs,
    required Map<String, FieldValue> fields,
    required Map<String, int> versionVector,
  }) : _fields = Map.unmodifiable(fields),
       versionVector = Map.unmodifiable(versionVector);

  final String id;
  final String workspaceId;
  final int createdAtMs;
  final Map<String, FieldValue> _fields;
  final Map<String, int> versionVector;

  String? _digest;

  factory ContentItem.create({
    required String id,
    required String workspaceId,
    required Hlc stamp,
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
    if (!isValidEntityId(id) || !isValidEntityId(workspaceId)) {
      throw ArgumentError('Invalid item or workspace id.');
    }
    final values = <String, Object?>{
      'title': title,
      'body': body,
      'kind': kind.name,
      'category': category,
      'tags': tags,
      'state': state.name,
      'priority': priority.name,
      'dueAt': dueAt?.toUtc().millisecondsSinceEpoch,
      'completedAt': null,
      'url': url,
      'parentId': parentId,
      'attachmentIds': attachmentIds,
      'deleted': false,
    };
    final fields = <String, FieldValue>{
      for (final entry in values.entries)
        entry.key: FieldValue(normalizeField(entry.key, entry.value), stamp, 1),
    };
    return ContentItem._(
      id: id,
      workspaceId: workspaceId,
      createdAtMs: stamp.wallMs,
      fields: fields,
      versionVector: {stamp.deviceId: 1},
    );
  }

  // ---- typed accessors -------------------------------------------------

  Object? raw(String field) => _fields[field]?.value;
  FieldValue? register(String field) => _fields[field];
  Iterable<String> get fieldNames => _fields.keys;

  String get title => (raw('title') as String?) ?? '';
  String get body => (raw('body') as String?) ?? '';
  String get category => (raw('category') as String?) ?? kDefaultCategory;
  String? get url => raw('url') as String?;
  String? get parentId => raw('parentId') as String?;
  bool get deleted => raw('deleted') == true;
  List<String> get tags => ((raw('tags') as List?) ?? const [])
      .cast<String>()
      .toList(growable: false);
  List<String> get attachmentIds =>
      ((raw('attachmentIds') as List?) ?? const []).cast<String>().toList(
        growable: false,
      );

  ContentKind get kind =>
      ContentKind.values.asNameMap()[raw('kind')] ?? ContentKind.note;
  TaskState get state =>
      TaskState.values.asNameMap()[raw('state')] ?? TaskState.inbox;
  Priority get priority =>
      Priority.values.asNameMap()[raw('priority')] ?? Priority.normal;

  DateTime? get dueAt => _dateOf('dueAt');
  DateTime? get completedAt => _dateOf('completedAt');
  DateTime get createdAt =>
      DateTime.fromMillisecondsSinceEpoch(createdAtMs, isUtc: true).toLocal();

  int get updatedAtMs {
    var latest = createdAtMs;
    for (final field in _fields.values) {
      if (field.stamp.wallMs > latest) latest = field.stamp.wallMs;
    }
    return latest;
  }

  DateTime get updatedAt =>
      DateTime.fromMillisecondsSinceEpoch(updatedAtMs, isUtc: true).toLocal();

  bool get isDone => state == TaskState.done || state == TaskState.archived;

  String get displayTitle {
    if (title.trim().isNotEmpty) return title.trim();
    final firstLine = body.trim().split('\n').first.trim();
    if (firstLine.isNotEmpty) {
      return firstLine.length > 80
          ? '${firstLine.substring(0, 80)}…'
          : firstLine;
    }
    if (url != null && url!.isNotEmpty) return url!;
    return '(untitled)';
  }

  /// Lower-cased text used for local substring search.
  /// A deleted item with nothing left to restore: what `eraseDeleted` leaves
  /// behind. The tombstone is kept only so the erasure replicates.
  bool get isErased =>
      deleted &&
      title.isEmpty &&
      body.isEmpty &&
      url == null &&
      tags.isEmpty &&
      attachmentIds.isEmpty;

  String get searchText => [
    title,
    body,
    category,
    url ?? '',
    tags.join(' '),
  ].join('\n').toLowerCase();

  /// Identifies the replicated state. Two replicas with equal digests hold
  /// identical field values because merging is deterministic.
  String get digest => _digest ??= _computeDigest();

  String _computeDigest() {
    final keys = versionVector.keys.toList()..sort();
    final canonical = jsonEncode({for (final k in keys) k: versionVector[k]});
    return hash.sha256
        .convert(utf8.encode(canonical))
        .toString()
        .substring(0, 32);
  }

  DateTime? _dateOf(String field) {
    final value = raw(field);
    if (value is! int) return null;
    return DateTime.fromMillisecondsSinceEpoch(value, isUtc: true).toLocal();
  }

  // ---- local edits -----------------------------------------------------

  /// Applies a local edit. Only fields whose value actually changes receive
  /// the new timestamp. Returns this instance if nothing changed.
  ContentItem edit(Map<String, Object?> changes, {required Hlc stamp}) {
    final device = stamp.deviceId;
    final seq = (versionVector[device] ?? 0) + 1;
    final fields = Map<String, FieldValue>.of(_fields);
    var changed = false;
    changes.forEach((name, value) {
      if (!kFieldNames.contains(name)) {
        throw ArgumentError.value(name, 'changes', 'Unknown field.');
      }
      final normalized = normalizeField(name, value);
      final current = fields[name];
      if (current != null && _sameValue(current.value, normalized)) return;
      fields[name] = FieldValue(normalized, stamp, seq);
      changed = true;
    });
    if (!changed) return this;
    return ContentItem._(
      id: id,
      workspaceId: workspaceId,
      createdAtMs: createdAtMs,
      fields: fields,
      versionVector: {...versionVector, device: seq},
    );
  }

  // ---- replication -----------------------------------------------------

  static MergeResult merge(ContentItem local, ContentItem remote) {
    if (local.id != remote.id || local.workspaceId != remote.workspaceId) {
      throw ArgumentError('Cannot merge different items.');
    }
    final fields = <String, FieldValue>{};
    final conflicts = <FieldConflict>[];
    final names = {...local._fields.keys, ...remote._fields.keys};

    for (final name in names) {
      final l = local._fields[name];
      final r = remote._fields[name];
      if (l == null) {
        fields[name] = r!;
        continue;
      }
      if (r == null) {
        fields[name] = l;
        continue;
      }
      if (l.stamp == r.stamp && l.seq == r.seq) {
        fields[name] = l;
        continue;
      }
      final localSawRemote =
          (local.versionVector[r.stamp.deviceId] ?? 0) >= r.seq;
      final remoteSawLocal =
          (remote.versionVector[l.stamp.deviceId] ?? 0) >= l.seq;

      if (localSawRemote && !remoteSawLocal) {
        fields[name] = l;
      } else if (remoteSawLocal && !localSawRemote) {
        fields[name] = r;
      } else {
        final localWins = l.stamp.compareTo(r.stamp) >= 0;
        final winner = localWins ? l : r;
        final loser = localWins ? r : l;
        fields[name] = winner;
        final concurrent = !localSawRemote && !remoteSawLocal;
        if (concurrent &&
            kTextFields.contains(name) &&
            !_sameValue(l.value, r.value)) {
          conflicts.add(
            FieldConflict(
              itemId: local.id,
              workspaceId: local.workspaceId,
              field: name,
              keptValue: winner.value,
              discardedValue: loser.value,
              discardedStamp: loser.stamp.encode(),
            ),
          );
        }
      }
    }

    final vv = Map<String, int>.of(local.versionVector);
    remote.versionVector.forEach((device, seq) {
      if (seq > (vv[device] ?? 0)) vv[device] = seq;
    });

    final merged = ContentItem._(
      id: local.id,
      workspaceId: local.workspaceId,
      createdAtMs: local.createdAtMs < remote.createdAtMs
          ? local.createdAtMs
          : remote.createdAtMs,
      fields: fields,
      versionVector: vv,
    );
    return MergeResult(
      merged,
      conflicts,
      changed: merged.digest != local.digest,
    );
  }

  // ---- serialisation ---------------------------------------------------

  Map<String, Object?> toJson() => {
    'id': id,
    'ws': workspaceId,
    'created': createdAtMs,
    'vv': versionVector,
    'f': {for (final e in _fields.entries) e.key: e.value.toJson()},
  };

  String encode() => jsonEncode(toJson());

  /// Parses and strictly validates an item from storage or from a peer.
  /// Unknown fields are ignored; malformed or oversized values are rejected.
  factory ContentItem.fromJson(Object? json) {
    if (json is! Map) throw const FormatException('Item is not an object.');
    final id = json['id'];
    final ws = json['ws'];
    final created = json['created'];
    final vvJson = json['vv'];
    final fieldsJson = json['f'];
    if (id is! String ||
        ws is! String ||
        !isValidEntityId(id) ||
        !isValidEntityId(ws) ||
        created is! int ||
        created < 0 ||
        vvJson is! Map ||
        fieldsJson is! Map) {
      throw const FormatException('Item header is malformed.');
    }
    if (vvJson.isEmpty || vvJson.length > 64) {
      throw const FormatException('Item version vector is invalid.');
    }
    final vv = <String, int>{};
    vvJson.forEach((key, value) {
      if (key is! String || !isValidEntityId(key)) {
        throw const FormatException('Invalid device id in version vector.');
      }
      if (value is! int || value < 1 || value > 1 << 40) {
        throw const FormatException('Invalid version counter.');
      }
      vv[key] = value;
    });
    final fields = <String, FieldValue>{};
    fieldsJson.forEach((key, entry) {
      if (key is! String || !kFieldNames.contains(key)) return;
      if (entry is! Map) throw const FormatException('Field is malformed.');
      final h = entry['h'];
      final s = entry['s'];
      if (h is! String || s is! int || s < 1) {
        throw const FormatException('Field metadata is malformed.');
      }
      final stamp = Hlc.parse(h);
      if ((vv[stamp.deviceId] ?? 0) < s) {
        throw const FormatException('Field is newer than its version vector.');
      }
      fields[key] = FieldValue(normalizeField(key, entry['v']), stamp, s);
    });
    for (final required in const ['title', 'kind', 'deleted']) {
      if (!fields.containsKey(required)) {
        throw FormatException('Item is missing "$required".');
      }
    }
    return ContentItem._(
      id: id,
      workspaceId: ws,
      createdAtMs: created,
      fields: fields,
      versionVector: vv,
    );
  }

  factory ContentItem.decode(String text) =>
      ContentItem.fromJson(jsonDecode(text));
}

bool _sameValue(Object? a, Object? b) => jsonEncode(a) == jsonEncode(b);

/// Validates and normalises a field value. Throws [FormatException] for
/// anything out of range so it cannot enter storage from any source.
Object? normalizeField(String name, Object? value) {
  switch (name) {
    case 'title':
      return _text(value, name, kMaxTitleLength);
    case 'body':
      return _text(value, name, kMaxBodyLength);
    case 'category':
      final text = _text(value, name, kMaxCategoryLength).trim();
      final cleaned = text
          .split('/')
          .map((part) => part.trim())
          .where((part) => part.isNotEmpty)
          .join('/');
      return cleaned.isEmpty ? kDefaultCategory : cleaned;
    case 'kind':
      return _enumName(value, name, ContentKind.values);
    case 'state':
      return _enumName(value, name, TaskState.values);
    case 'priority':
      return _enumName(value, name, Priority.values);
    case 'dueAt':
    case 'completedAt':
      if (value == null) return null;
      if (value is! int || value < 0 || value > 4102444800000) {
        throw FormatException('Invalid date in "$name".');
      }
      return value;
    case 'url':
      if (value == null) return null;
      final url = _text(value, name, kMaxUrlLength).trim();
      return url.isEmpty ? null : url;
    case 'parentId':
      if (value == null) return null;
      if (value is! String || !isValidEntityId(value)) {
        throw const FormatException('Invalid parent id.');
      }
      return value;
    case 'tags':
      if (value is! List) throw const FormatException('Tags must be a list.');
      final seen = <String>{};
      final tags = <String>[];
      for (final raw in value) {
        if (raw is! String) throw const FormatException('Invalid tag.');
        final tag = raw
            .replaceAll(RegExp(r'[,\n\r\t\u0000]'), ' ')
            .trim()
            .replaceFirst(RegExp(r'^#+'), '')
            .trim()
            .replaceAll(RegExp(r'\s+'), '-')
            .toLowerCase();
        if (tag.isEmpty) continue;
        if (tag.length > kMaxTagLength) {
          throw const FormatException('Tag is too long.');
        }
        if (seen.add(tag)) tags.add(tag);
      }
      if (tags.length > kMaxTags) throw const FormatException('Too many tags.');
      return tags;
    case 'attachmentIds':
      if (value is! List || value.length > kMaxAttachmentsPerItem) {
        throw const FormatException('Invalid attachment list.');
      }
      final ids = <String>[];
      for (final raw in value) {
        if (raw is! String || !isValidEntityId(raw)) {
          throw const FormatException('Invalid attachment id.');
        }
        if (!ids.contains(raw)) ids.add(raw);
      }
      return ids;
    case 'deleted':
      if (value is! bool) throw const FormatException('Invalid deleted flag.');
      return value;
  }
  throw FormatException('Unknown field "$name".');
}

String _text(Object? value, String name, int maxLength) {
  if (value is! String) throw FormatException('"$name" must be text.');
  if (value.length > maxLength) {
    throw FormatException('"$name" exceeds $maxLength characters.');
  }
  return value.replaceAll('\u0000', '');
}

String _enumName(Object? value, String name, List<Enum> values) {
  if (value is! String || !values.any((e) => e.name == value)) {
    throw FormatException('Invalid value for "$name".');
  }
  return value;
}

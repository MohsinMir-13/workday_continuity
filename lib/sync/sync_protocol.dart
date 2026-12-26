import 'dart:convert';
import 'dart:typed_data';

import '../data/content_repository.dart';
import '../domain/content_item.dart';
import '../domain/sync_models.dart';
import '../relay/relay_crypto.dart';
import '../relay/relay_key_store.dart';

/// Application-level sync protocol. It runs *inside* an authenticated,
/// end-to-end encrypted session (see TrustedSessionHandshake / SecureSession)
/// and knows nothing about transports, so it can be tested with the
/// initiator wired directly to the responder.
///
/// Synchronisation is state-based and idempotent: both sides compare a digest
/// per item, exchange full item states for those that differ, and merge with
/// [ContentItem.merge]. Repeating or interrupting a sync is always safe.

const int kSyncMessageBudgetBytes = 256 * 1024;
const int kSyncAttachmentChunkBytes = 96 * 1024;
const int kSyncPullBatch = 100;
const int kSyncMaxPushItems = 200;

typedef SyncSend =
    Future<Map<String, Object?>> Function(Map<String, Object?> request);

class SyncProtocolException implements Exception {
  const SyncProtocolException(this.code);
  final String code;
  @override
  String toString() => switch (code) {
    'not_member' => 'The other device does not share this workspace with you.',
    'not_found' => 'The other device does not have the requested data.',
    _ => 'Sync failed: $code',
  };
}

Map<String, Object?> _error(String code) => {'ok': false, 'error': code};

/// Serves requests from one authenticated peer.
class SyncResponder {
  SyncResponder({
    required this.repo,
    required this.peerDeviceId,
    this.relayKeys,
  });

  final ContentRepository repo;
  final String peerDeviceId;

  /// Present when the optional relay is available; used only to hand workspace
  /// keys to other members over this already-authenticated session.
  final RelayKeyStore? relayKeys;
  _IncomingAttachment? _incoming;

  Future<Map<String, Object?>> handle(Map<String, Object?> request) async {
    try {
      switch (request['t']) {
        case 'manifest':
          return _manifest(request);
        case 'pull':
          return _pull(request);
        case 'push':
          return _push(request);
        case 'att_need':
          return _attachmentsNeeded(request);
        case 'att_get':
          return _attachmentGet(request);
        case 'att_put':
          return _attachmentPut(request);
        case 'wskeys':
          return _workspaceKeys(request);
        case 'bye':
          _incoming = null;
          return {'ok': true};
      }
      return _error('unknown_request');
    } on FormatException catch (error) {
      return _error('invalid: ${error.message}');
    }
  }

  String? _authorizedWorkspace(Map<String, Object?> request) {
    final ws = request['ws'];
    if (ws is! String || !isValidEntityId(ws)) {
      throw const FormatException('workspace id');
    }
    // Membership and trust are re-checked on every request, so revoking a
    // device takes effect immediately even for an open session.
    return repo.isMember(ws, peerDeviceId) ? ws : null;
  }

  /// Exchanges relay key sets with a member. The peer is trusted and a member
  /// (checked on every request) and the session is end-to-end encrypted.
  Map<String, Object?> _workspaceKeys(Map<String, Object?> request) {
    final ws = _authorizedWorkspace(request);
    if (ws == null) return _error('not_member');
    final store = relayKeys;
    if (store == null) return {'ok': true, 'keys': null};
    final theirs = request['keys'];
    if (theirs != null) {
      try {
        store.merge(ws, WorkspaceKeys.fromJson(ws, theirs));
      } on RelayCryptoException {
        throw const FormatException('keys');
      }
    }
    return {'ok': true, 'keys': store.load(ws)?.toJson()};
  }

  Map<String, Object?> _manifest(Map<String, Object?> request) {
    final ws = _authorizedWorkspace(request);
    if (ws == null) return _error('not_member');
    final after = request['after'];
    final limit = request['limit'];
    final page = repo.manifestPage(
      ws,
      after: after is String ? after : null,
      limit: limit is int ? limit.clamp(1, 2000).toInt() : 2000,
    );
    final workspace = repo.workspace(ws);
    return {
      'ok': true,
      'name': workspace?.name ?? '',
      'entries': [
        for (final (id, digest) in page) [id, digest],
      ],
      'more':
          page.length >= (limit is int ? limit.clamp(1, 2000).toInt() : 2000),
    };
  }

  Map<String, Object?> _pull(Map<String, Object?> request) {
    final ws = _authorizedWorkspace(request);
    if (ws == null) return _error('not_member');
    final ids = _stringList(request['ids'], max: kSyncPullBatch);
    final items = <Map<String, Object?>>[];
    final remaining = <String>[];
    var budget = 0;
    for (final id in ids) {
      final item = repo.get(id);
      if (item == null || item.workspaceId != ws) continue;
      final encodedSize = item.encode().length;
      if (items.isNotEmpty && budget + encodedSize > kSyncMessageBudgetBytes) {
        remaining.add(id);
        continue;
      }
      budget += encodedSize;
      items.add(item.toJson());
    }
    return {'ok': true, 'items': items, 'remaining': remaining};
  }

  Map<String, Object?> _push(Map<String, Object?> request) {
    final ws = _authorizedWorkspace(request);
    if (ws == null) return _error('not_member');
    final raw = request['items'];
    if (raw is! List || raw.length > kSyncMaxPushItems) {
      throw const FormatException('items');
    }
    var applied = 0;
    var conflicts = 0;
    var rejected = 0;
    for (final entry in raw) {
      try {
        final item = ContentItem.fromJson(entry);
        if (item.workspaceId != ws) {
          rejected++;
          continue;
        }
        final outcome = repo.applyRemote(item);
        if (outcome.changed) applied++;
        conflicts += outcome.conflicts;
      } on FormatException {
        rejected++;
      }
    }
    return {
      'ok': true,
      'applied': applied,
      'conflicts': conflicts,
      'rejected': rejected,
    };
  }

  Map<String, Object?> _attachmentsNeeded(Map<String, Object?> request) {
    final ws = _authorizedWorkspace(request);
    if (ws == null) return _error('not_member');
    final ids = _stringList(request['ids'], max: 200);
    return {
      'ok': true,
      'need': [
        for (final id in ids)
          if (repo.attachmentMeta(id) == null) id,
      ],
    };
  }

  Map<String, Object?> _attachmentGet(Map<String, Object?> request) {
    final ws = _authorizedWorkspace(request);
    if (ws == null) return _error('not_member');
    final id = request['id'];
    final offset = request['offset'];
    if (id is! String || offset is! int || offset < 0) {
      throw const FormatException('attachment request');
    }
    final meta = repo.attachmentMeta(id);
    final bytes = repo.attachmentBytes(id);
    if (meta == null || bytes == null || meta.workspaceId != ws) {
      return _error('not_found');
    }
    if (offset > bytes.length) throw const FormatException('offset');
    final end = (offset + kSyncAttachmentChunkBytes)
        .clamp(0, bytes.length)
        .toInt();
    return {
      'ok': true,
      'meta': meta.toJson(),
      'offset': offset,
      'data': base64Encode(bytes.sublist(offset, end)),
      'done': end >= bytes.length,
    };
  }

  Map<String, Object?> _attachmentPut(Map<String, Object?> request) {
    final ws = _authorizedWorkspace(request);
    if (ws == null) return _error('not_member');
    final meta = AttachmentMeta.fromJson(request['meta']);
    final offset = request['offset'];
    final data = request['data'];
    if (meta.workspaceId != ws || offset is! int || data is! String) {
      throw const FormatException('attachment upload');
    }
    final chunk = base64Decode(data);
    if (chunk.length > kSyncAttachmentChunkBytes) {
      throw const FormatException('chunk too large');
    }
    var state = _incoming;
    if (offset == 0) {
      state = _incoming = _IncomingAttachment(meta);
    }
    if (state == null || state.meta.id != meta.id || state.received != offset) {
      _incoming = null;
      throw const FormatException('out-of-order upload');
    }
    if (state.received + chunk.length > meta.size) {
      _incoming = null;
      throw const FormatException('upload exceeds declared size');
    }
    state.builder.add(chunk);
    state.received += chunk.length;
    if (state.received == meta.size) {
      _incoming = null;
      repo.importAttachment(meta, state.builder.takeBytes());
      return {'ok': true, 'done': true};
    }
    return {'ok': true, 'done': false};
  }
}

class _IncomingAttachment {
  _IncomingAttachment(this.meta);
  final AttachmentMeta meta;
  final BytesBuilder builder = BytesBuilder(copy: false);
  int received = 0;
}

/// Drives a sync of one workspace against a connected peer.
class SyncInitiator {
  SyncInitiator({
    required this.repo,
    required this.send,
    required this.peerDeviceId,
    this.onProgress,
    this.relayKeys,
  });

  final RelayKeyStore? relayKeys;
  final ContentRepository repo;
  final SyncSend send;
  final String peerDeviceId;
  final void Function(String message)? onProgress;

  Future<Map<String, Object?>> _call(Map<String, Object?> request) async {
    final reply = await send(request);
    if (reply['ok'] != true) {
      throw SyncProtocolException((reply['error'] as String?) ?? 'unknown');
    }
    return reply;
  }

  Future<SyncSummary> run(String workspaceId) async {
    if (!repo.isMember(workspaceId, peerDeviceId)) {
      throw const SyncProtocolException('not_member');
    }
    onProgress?.call('Comparing items');
    final remote = <String, String>{};
    String? after;
    String remoteName = '';
    var manifestPages = 0;
    while (true) {
      final reply = await _call({
        't': 'manifest',
        'ws': workspaceId,
        'after': after,
        'limit': 2000,
      });
      remoteName = (reply['name'] as String?) ?? remoteName;
      final entries = reply['entries'];
      if (entries is! List) throw const SyncProtocolException('bad_manifest');
      for (final entry in entries) {
        if (entry is! List ||
            entry.length != 2 ||
            entry[0] is! String ||
            entry[1] is! String) {
          throw const SyncProtocolException('bad_manifest');
        }
        remote[entry[0] as String] = entry[1] as String;
      }
      if (reply['more'] == true && entries.isNotEmpty) {
        // A peer that keeps answering "more" without moving the cursor, or that
        // streams endlessly, must not be able to hold this loop open.
        final next = (entries.last as List)[0] as String;
        if (next == after || ++manifestPages > kMaxManifestPages) {
          throw const SyncProtocolException('bad_manifest');
        }
        after = next;
      } else {
        break;
      }
    }

    final workspace = repo.workspace(workspaceId);
    if (workspace != null &&
        workspace.name == kPlaceholderWorkspaceName &&
        remoteName.isNotEmpty) {
      repo.renameWorkspace(workspaceId, remoteName);
    }

    final local = repo.manifest(workspaceId);
    final toPull = <String>[
      for (final entry in remote.entries)
        if (local[entry.key] != entry.value) entry.key,
    ];
    final differing = <String>{
      ...toPull,
      for (final entry in local.entries)
        if (remote[entry.key] != entry.value) entry.key,
    };

    // ---- pull -----------------------------------------------------------
    var received = 0;
    var conflicts = 0;
    var pending = List<String>.of(toPull);
    var rounds = 0;
    while (pending.isNotEmpty) {
      if (++rounds > 20000)
        throw const SyncProtocolException('too_many_rounds');
      onProgress?.call(
        'Receiving ${toPull.length - pending.length}/${toPull.length}',
      );
      final batch = pending.take(kSyncPullBatch).toList();
      final reply = await _call({'t': 'pull', 'ws': workspaceId, 'ids': batch});
      final items = reply['items'];
      final remaining = _stringList(reply['remaining'], max: kSyncPullBatch);
      if (items is! List) throw const SyncProtocolException('bad_pull');
      if (items.isEmpty && remaining.isNotEmpty) {
        throw const SyncProtocolException('no_progress');
      }
      final requested = batch.toSet();
      for (final entry in items) {
        final item = ContentItem.fromJson(entry);
        // Only accept what was asked for, in this workspace.
        if (!requested.contains(item.id) || item.workspaceId != workspaceId) {
          throw const SyncProtocolException('unexpected_item');
        }
        final outcome = repo.applyRemote(item);
        if (outcome.changed) received++;
        conflicts += outcome.conflicts;
      }
      pending = [...remaining, ...pending.skip(kSyncPullBatch)];
    }

    // ---- push -----------------------------------------------------------
    final afterMerge = repo.manifest(workspaceId);
    final toPush = [
      for (final id in differing)
        if (afterMerge.containsKey(id) && afterMerge[id] != remote[id]) id,
    ];
    var sent = 0;
    var batch = <Map<String, Object?>>[];
    var batchBytes = 0;
    Future<void> flush() async {
      if (batch.isEmpty) return;
      onProgress?.call('Sending ${sent + batch.length}/${toPush.length}');
      await _call({'t': 'push', 'ws': workspaceId, 'items': batch});
      sent += batch.length;
      batch = <Map<String, Object?>>[];
      batchBytes = 0;
    }

    for (final item in repo.itemsByIds(workspaceId, toPush)) {
      final size = item.encode().length;
      if (batch.isNotEmpty &&
          (batchBytes + size > kSyncMessageBudgetBytes ||
              batch.length >= kSyncMaxPushItems)) {
        await flush();
      }
      batch.add(item.toJson());
      batchBytes += size;
    }
    await flush();

    // ---- attachments ------------------------------------------------------
    var attachmentsReceived = 0;
    for (final id in repo.missingAttachmentIds(workspaceId)) {
      onProgress?.call('Receiving attachment');
      if (await _downloadAttachment(workspaceId, id)) attachmentsReceived++;
    }
    var attachmentsSent = 0;
    final mine = repo
        .referencedAttachmentIds(workspaceId)
        .where((id) => repo.attachmentMeta(id) != null)
        .toList();
    for (var i = 0; i < mine.length; i += 200) {
      final ids = mine.skip(i).take(200).toList();
      final reply = await _call({
        't': 'att_need',
        'ws': workspaceId,
        'ids': ids,
      });
      for (final id in _stringList(reply['need'], max: 200)) {
        if (!ids.contains(id)) continue;
        onProgress?.call('Sending attachment');
        await _uploadAttachment(workspaceId, id);
        attachmentsSent++;
      }
    }

    // Relay key sets travel only over this authenticated session.
    final store = relayKeys;
    if (store != null) {
      final reply = await send({
        't': 'wskeys',
        'ws': workspaceId,
        'keys': store.load(workspaceId)?.toJson(),
      });
      if (reply['ok'] == true && reply['keys'] != null) {
        try {
          store.merge(
            workspaceId,
            WorkspaceKeys.fromJson(workspaceId, reply['keys']),
          );
        } on RelayCryptoException {
          // A peer that sends unusable keys is ignored; items were already synced.
        }
      }
    }

    await send({'t': 'bye'});
    return SyncSummary(
      sent: sent,
      received: received,
      conflicts: conflicts,
      attachmentsSent: attachmentsSent,
      attachmentsReceived: attachmentsReceived,
    );
  }

  Future<bool> _downloadAttachment(String workspaceId, String id) async {
    final builder = BytesBuilder(copy: false);
    AttachmentMeta? meta;
    var offset = 0;
    while (true) {
      final Map<String, Object?> reply;
      try {
        reply = await _call({
          't': 'att_get',
          'ws': workspaceId,
          'id': id,
          'offset': offset,
        });
      } on SyncProtocolException catch (error) {
        if (error.code == 'not_found') return false;
        rethrow;
      }
      meta ??= AttachmentMeta.fromJson(reply['meta']);
      if (meta.id != id || meta.workspaceId != workspaceId) {
        throw const SyncProtocolException('unexpected_attachment');
      }
      final data = reply['data'];
      if (data is! String) throw const SyncProtocolException('bad_attachment');
      final chunk = base64Decode(data);
      builder.add(chunk);
      offset += chunk.length;
      if (offset > meta.size)
        throw const SyncProtocolException('attachment_too_large');
      if (reply['done'] == true) break;
      if (chunk.isEmpty) throw const SyncProtocolException('no_progress');
    }
    final complete = meta;
    if (complete == null) return false;
    return repo.importAttachment(complete, builder.takeBytes());
  }

  Future<void> _uploadAttachment(String workspaceId, String id) async {
    final meta = repo.attachmentMeta(id);
    final bytes = repo.attachmentBytes(id);
    if (meta == null || bytes == null) return;
    var offset = 0;
    while (offset < bytes.length) {
      final end = (offset + kSyncAttachmentChunkBytes)
          .clamp(0, bytes.length)
          .toInt();
      await _call({
        't': 'att_put',
        'ws': workspaceId,
        'meta': meta.toJson(),
        'offset': offset,
        'data': base64Encode(Uint8List.sublistView(bytes, offset, end)),
      });
      offset = end;
    }
  }
}

/// 2000 entries per page, so this allows 1,000,000 items per workspace.
const int kMaxManifestPages = 500;

List<String> _stringList(Object? value, {required int max}) {
  if (value is! List || value.length > max) {
    throw const FormatException('list');
  }
  return [
    for (final entry in value)
      if (entry is String && isValidEntityId(entry))
        entry
      else
        throw const FormatException('id'),
  ];
}

/// Name given to a workspace adopted from a peer before its real name is known.
const String kPlaceholderWorkspaceName = 'Shared workspace';

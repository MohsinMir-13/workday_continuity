import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import '../data/content_repository.dart';
import '../domain/content_item.dart';
import 'relay_api.dart';
import 'relay_crypto.dart';
import 'relay_key_store.dart';

class RelaySyncResult {
  const RelaySyncResult({
    this.pushed = 0,
    this.pulled = 0,
    this.conflicts = 0,
    this.blobsUploaded = 0,
    this.blobsDownloaded = 0,
    this.needKeys = 0,
    this.skipped = 0,
    this.peersNotEnrolled = 0,
  });
  final int pushed;
  final int pulled;
  final int conflicts;
  final int blobsUploaded;
  final int blobsDownloaded;

  /// Entries written with a key epoch this device does not have yet.
  final int needKeys;

  /// Entries that failed authentication or validation and were ignored.
  final int skipped;

  /// Members of the workspace that have not enrolled with this relay yet.
  final int peersNotEnrolled;
}

class RelayNeedsKeys implements Exception {
  const RelayNeedsKeys();
  @override
  String toString() =>
      'This workspace has no relay key on this device. Turn the relay on where the workspace was created, '
      'then sync directly with that device once.';
}

class RelayNotMember implements Exception {
  const RelayNotMember();
  @override
  String toString() =>
      'This device is not a member of the workspace on the relay yet. Another member must run a relay sync '
      'first; it will add this device.';
}

const int _maxPullPages = 2000;
const int _pushBatch = 50;
const int _deleteBatch = 200;
const int _pushBatchBytes = 3 * 1024 * 1024;
const int _maxEntryBytes = 700 * 1024;
const int _maxBlobParts = 32;
const int _maxBlobsPerRun = 200;

/// One manual, bounded synchronisation of a shared workspace through the relay.
/// There is no background loop: it runs when the person asks for it.
///
/// Convergence: items are state-based CRDTs, so the relay can keep just the
/// newest envelope per item. Each run pulls and merges first, and any item
/// whose merged state differs from what the relay holds is uploaded again.
class RelaySync {
  RelaySync({
    required this.repo,
    required this.keys,
    required this.api,
    required this.selfDeviceId,
    this.onProgress,
  });

  final ContentRepository repo;
  final RelayKeyStore keys;
  final RelayApi api;
  final String selfDeviceId;
  final void Function(String message)? onProgress;

  Future<RelaySyncResult> sync(String workspaceId) async {
    final workspaceKeys = keys.load(workspaceId);
    if (workspaceKeys == null) throw const RelayNeedsKeys();

    onProgress?.call('Connecting to the relay');
    try {
      await api.ensureWorkspace(workspaceId);
    } on RelayException catch (e) {
      if (e.isForbidden) throw const RelayNotMember();
      rethrow;
    }

    // 1. Revoked devices leave the relay and the minimum key epoch goes up, so
    //    a lagging or stolen device can neither read nor write new data.
    final removals = keys.pendingRemovals(workspaceId);
    for (final deviceId in removals) {
      try {
        await api.removeMember(workspaceId, deviceId);
      } on RelayException catch (e) {
        if (!e.isNotFound && !e.isForbidden) rethrow;
      }
      keys.clearRemoval(workspaceId, deviceId);
    }
    if (removals.isNotEmpty)
      await api.raiseEpoch(workspaceId, workspaceKeys.currentEpoch);

    // 2. Members this device knows about are added on the relay (idempotent).
    var notEnrolled = 0;
    for (final peer in repo.memberIds(workspaceId)) {
      if (peer == selfDeviceId || !repo.isMember(workspaceId, peer)) continue;
      try {
        await api.addMember(workspaceId, peer);
      } on RelayException catch (e) {
        if (e.isNotFound) {
          notEnrolled++;
        } else if (!(e.status == 429 && e.code == 'limit')) {
          rethrow;
        }
      }
    }

    // 3. Entries this device uploaded under an index key the members no
    //    longer use are unreadable leftovers; remove them.
    await _removeStale(workspaceId, workspaceKeys);

    // 4. Pull and merge.
    final pull = await _pull(workspaceId, workspaceKeys);

    // 5. Push what the relay does not have in its current form.
    final pushed = await _push(workspaceId, workspaceKeys);

    // 5. Attachments.
    final up = await _uploadBlobs(workspaceId, workspaceKeys);
    final down = await _downloadBlobs(workspaceId, workspaceKeys);

    return RelaySyncResult(
      pushed: pushed,
      pulled: pull.pulled,
      conflicts: pull.conflicts,
      blobsUploaded: up,
      blobsDownloaded: down,
      needKeys: pull.needKeys,
      skipped: pull.skipped,
      peersNotEnrolled: notEnrolled,
    );
  }

  Future<void> _removeStale(String ws, WorkspaceKeys current) async {
    for (final oldIndex in keys.staleIndexKeys(ws)) {
      onProgress?.call('Removing old copies');
      // Same epochs, old index key: gives the pseudonyms used before.
      final old = current.withIndexKey(oldIndex);
      final itemKeys = [
        for (final id in repo.manifest(ws).keys) await old.itemKey(id),
      ];
      for (var i = 0; i < itemKeys.length; i += _deleteBatch) {
        await api.deleteEntries(
          ws,
          itemKeys.sublist(i, min(i + _deleteBatch, itemKeys.length)),
        );
      }
      for (final id in repo.referencedAttachmentIds(ws)) {
        await api.deleteBlob(ws, await old.blobId(id));
      }
      keys.clearStaleIndex(ws, oldIndex); // only once everything went
    }
  }

  Future<({int pulled, int conflicts, int needKeys, int skipped})> _pull(
    String ws,
    WorkspaceKeys workspaceKeys,
  ) async {
    var cursor = keys.cursor(ws);
    var safeCursor = cursor;
    var blocked = false;
    var pulled = 0;
    var conflicts = 0;
    var needKeys = 0;
    var skipped = 0;
    for (var page = 0; page < _maxPullPages; page++) {
      onProgress?.call('Receiving');
      final reply = await api.pull(ws, cursor);
      final entries = reply['entries'];
      if (entries is! List) throw const RelayException(0, 'bad_reply');
      var last = cursor;
      for (final entry in entries) {
        if (entry is! Map) continue;
        final k = entry['k'];
        final seq = entry['s'];
        final blob = b64uDecode(entry['b']);
        if (k is! String || seq is! int || seq <= last || blob == null) {
          skipped++;
          continue;
        }
        last = seq;
        try {
          final (_, plain) = await workspaceKeys.openItem(blob, k);
          final item = ContentItem.fromJson(jsonDecode(utf8.decode(plain)));
          // The relay must not be able to move an entry onto another item.
          if (item.workspaceId != ws ||
              await workspaceKeys.itemKey(item.id) != k) {
            skipped++;
          } else {
            final outcome = repo.applyRemote(item);
            if (outcome.changed) pulled++;
            conflicts += outcome.conflicts;
            final merged = repo.get(item.id);
            if (merged != null && merged.digest == item.digest) {
              keys.markPushed(ws, item.id, item.digest);
            } else {
              keys.markDirty(
                ws,
                item.id,
              ); // we are ahead of the relay for this item
            }
          }
        } on RelayCryptoException catch (e) {
          if (e.message.startsWith('Missing key')) {
            needKeys++;
            blocked = true; // retry after the key arrives; do not skip past it
          } else {
            skipped++;
          }
        } on FormatException {
          skipped++;
        }
        if (!blocked) safeCursor = seq;
      }
      if (!blocked && reply['head'] is int && entries.isEmpty)
        safeCursor = last;
      if (reply['more'] != true || last == cursor) break;
      cursor = last;
    }
    if (safeCursor > keys.cursor(ws)) keys.setCursor(ws, safeCursor);
    return (
      pulled: pulled,
      conflicts: conflicts,
      needKeys: needKeys,
      skipped: skipped,
    );
  }

  Future<int> _push(String ws, WorkspaceKeys workspaceKeys) async {
    final manifest = repo.manifest(ws);
    final pushedDigests = keys.pushedDigests(ws);
    final dirty = [
      for (final e in manifest.entries)
        if (pushedDigests[e.key] != e.value) e.key,
    ];
    final epoch = workspaceKeys.currentEpoch;
    var sent = 0;
    var batch = <({String k, int e, List<int> b})>[];
    var batchIds = <(String, String)>[];
    var batchBytes = 0;

    Future<void> flush() async {
      if (batch.isEmpty) return;
      onProgress?.call('Sending ${sent + batch.length}/${dirty.length}');
      final reply = await api.push(ws, batch);
      for (final (id, digest) in batchIds) {
        keys.markPushed(ws, id, digest);
      }
      // The relay numbers a push's entries consecutively. If they follow the
      // cursor directly, nothing from another device arrived in between, so
      // the next pull can start after them instead of downloading our own
      // entries again. Otherwise the cursor stays and they are pulled (and
      // ignored by the merge) as before.
      final seqs = reply['seqs'];
      if (seqs is List && seqs.isNotEmpty && seqs.every((s) => s is int)) {
        final first = seqs.first as int;
        final last = seqs.last as int;
        if (first == keys.cursor(ws) + 1 && last == first + seqs.length - 1) {
          keys.setCursor(ws, last);
        }
      }
      sent += batch.length;
      batch = [];
      batchIds = [];
      batchBytes = 0;
    }

    for (final item in repo.itemsByIds(ws, dirty)) {
      final k = await workspaceKeys.itemKey(item.id);
      final sealed = await workspaceKeys.sealItem(
        epoch,
        k,
        utf8.encode(item.encode()),
      );
      if (sealed.length > _maxEntryBytes)
        continue; // too large for the relay; stays local
      if (batch.isNotEmpty &&
          (batch.length >= _pushBatch ||
              batchBytes + sealed.length > _pushBatchBytes)) {
        await flush();
      }
      batch.add((k: k, e: epoch, b: sealed));
      batchIds.add((item.id, item.digest));
      batchBytes += sealed.length;
    }
    await flush();
    return sent;
  }

  // ---- attachments ---------------------------------------------------------
  // Blob layout: part 0 = sealed JSON metadata, parts 1..n = file data in 1 MiB
  // pieces. Every part is authenticated together with its position and the
  // total number of parts, so parts cannot be reordered, dropped or mixed.

  Future<int> _uploadBlobs(String ws, WorkspaceKeys workspaceKeys) async {
    var uploaded = 0;
    final epoch = workspaceKeys.currentEpoch;
    for (final id in repo.referencedAttachmentIds(ws)) {
      if (uploaded >= _maxBlobsPerRun) break;
      final meta = repo.attachmentMeta(id);
      if (meta == null || keys.blobUploaded(ws, id)) continue;
      final blobId = await workspaceKeys.blobId(id);
      final dataParts = (meta.size + kRelayPlainPart - 1) ~/ kRelayPlainPart;
      final total = 1 + dataParts;
      if (total > _maxBlobParts) continue;
      final existing = await api.blobInfo(ws, blobId);
      if (existing != null && existing['parts'] == total) {
        keys.markBlobUploaded(ws, id);
        continue;
      }
      final bytes = repo.attachmentBytes(id);
      if (bytes == null) continue;
      onProgress?.call('Sending attachment');
      await api.putBlobPart(
        ws,
        blobId,
        0,
        await workspaceKeys.sealBlobPart(
          epoch,
          blobId,
          0,
          total,
          utf8.encode(jsonEncode(meta.toJson())),
        ),
      );
      for (var i = 0; i < dataParts; i++) {
        final end = ((i + 1) * kRelayPlainPart).clamp(0, bytes.length).toInt();
        final chunk = Uint8List.sublistView(bytes, i * kRelayPlainPart, end);
        await api.putBlobPart(
          ws,
          blobId,
          i + 1,
          await workspaceKeys.sealBlobPart(epoch, blobId, i + 1, total, chunk),
        );
      }
      keys.markBlobUploaded(ws, id);
      uploaded++;
    }
    return uploaded;
  }

  Future<int> _downloadBlobs(String ws, WorkspaceKeys workspaceKeys) async {
    var downloaded = 0;
    for (final id in repo.missingAttachmentIds(ws).take(_maxBlobsPerRun)) {
      final blobId = await workspaceKeys.blobId(id);
      final info = await api.blobInfo(ws, blobId);
      final total = info?['parts'];
      if (total is! int || total < 2 || total > _maxBlobParts) continue;
      onProgress?.call('Receiving attachment');
      try {
        final meta = AttachmentMeta.fromJson(
          jsonDecode(
            utf8.decode(
              await workspaceKeys.openBlobPart(
                await api.getBlobPart(ws, blobId, 0),
                blobId,
                0,
                total,
              ),
            ),
          ),
        );
        if (meta.id != id ||
            meta.workspaceId != ws ||
            (meta.size + kRelayPlainPart - 1) ~/ kRelayPlainPart != total - 1) {
          continue;
        }
        final data = BytesBuilder(copy: false);
        for (var i = 1; i < total; i++) {
          data.add(
            await workspaceKeys.openBlobPart(
              await api.getBlobPart(ws, blobId, i),
              blobId,
              i,
              total,
            ),
          );
          if (data.length > meta.size) break;
        }
        if (repo.importAttachment(meta, data.takeBytes())) downloaded++;
      } on RelayCryptoException {
        continue; // incomplete or foreign upload; try again next time
      } on FormatException {
        continue; // failed the integrity check or malformed metadata
      } on RelayException catch (e) {
        if (e.isNotFound) continue;
        rethrow;
      }
    }
    return downloaded;
  }
}

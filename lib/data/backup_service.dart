import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../domain/content_item.dart';
import '../domain/workspace_models.dart';
import '../security/key_vault.dart';
import 'content_repository.dart';
import '../brand.dart';

const String _backupMagic = 'WORKDAY-CONTINUITY-BACKUP';
const int kMaxBackupBytes = 400 * 1024 * 1024;

class RestoreSummary {
  const RestoreSummary({
    required this.workspaces,
    required this.itemsAdded,
    required this.itemsUpdated,
    required this.attachments,
    required this.conflicts,
  });
  final int workspaces;
  final int itemsAdded;
  final int itemsUpdated;
  final int attachments;
  final int conflicts;
}

/// Encrypted export/import of workspace content.
///
/// A backup is gzip-compressed JSON sealed with AES-256-GCM. The key comes
/// either from the recovery key (random 256-bit) or from a passphrase run
/// through Argon2id. The device identity is deliberately *not* included:
/// restoring onto a new device gives it a new identity that must be paired
/// again, so one identity can never be silently cloned. Restoring merges with
/// the same CRDT rules as sync, so it never overwrites newer local edits.
class BackupService {
  BackupService(this.repo);
  final ContentRepository repo;

  Future<Uint8List> export({
    required List<String> workspaceIds,
    List<int>? recoveryKey,
    String? passphrase,
    KdfParams kdf = KdfParams.standard,
  }) async {
    if ((recoveryKey == null) == (passphrase == null)) {
      throw ArgumentError('Provide either a recovery key or a passphrase.');
    }
    final workspaces = <Map<String, Object?>>[];
    final items = <Object?>[];
    final attachments = <Object?>[];
    final categories = <Object?>[];
    for (final id in workspaceIds) {
      final workspace = repo.workspace(id);
      if (workspace == null) continue;
      workspaces.add({
        'id': id,
        'name': workspace.name,
        'mode': workspace.mode.name,
      });
      for (final item in repo.query(
        ItemQuery(workspaceId: id, includeDeleted: true),
      )) {
        items.add(item.toJson());
      }
      for (final meta in repo.attachmentsForWorkspace(id)) {
        final bytes = repo.attachmentBytes(meta.id);
        if (bytes != null) {
          attachments.add({'meta': meta.toJson(), 'data': base64Encode(bytes)});
        }
      }
      for (final path in repo.categories(id)) {
        categories.add({'ws': id, 'path': path});
      }
    }
    final payload = utf8.encode(
      jsonEncode({
        'v': 1,
        'created': DateTime.now().toUtc().toIso8601String(),
        'workspaces': workspaces,
        'items': items,
        'attachments': attachments,
        'categories': categories,
      }),
    );
    final compressed = gzip.encode(payload);
    final wrapped = recoveryKey != null
        ? await VaultCrypto.wrapWithRecoveryKey(recoveryKey, compressed)
        : await VaultCrypto.wrapWithPassphrase(
            passphrase!,
            compressed,
            params: kdf,
          );
    return Uint8List.fromList(
      utf8.encode(
        jsonEncode({'magic': _backupMagic, 'v': 1, 'wrapped': wrapped}),
      ),
    );
  }

  Future<RestoreSummary> restore(
    List<int> file, {
    List<int>? recoveryKey,
    String? passphrase,
    String? profileId,
  }) async {
    if (file.length > kMaxBackupBytes) {
      throw const FormatException('Backup file is too large.');
    }
    final envelope = jsonDecode(utf8.decode(file));
    if (envelope is! Map ||
        envelope['magic'] != _backupMagic ||
        envelope['v'] != 1 ||
        envelope['wrapped'] is! String) {
      throw const FormatException('This is not a $kAppName backup.');
    }
    final wrapped = envelope['wrapped'] as String;
    final compressed = recoveryKey != null
        ? await VaultCrypto.unwrapWithRecoveryKey(recoveryKey, wrapped)
        : passphrase != null
        ? await VaultCrypto.unwrapWithPassphrase(passphrase, wrapped)
        : throw ArgumentError('Provide the recovery key or backup passphrase.');
    final decoded = jsonDecode(utf8.decode(gzip.decode(compressed)));
    if (decoded is! Map || decoded['v'] != 1) {
      throw const FormatException('Unsupported backup version.');
    }

    // Validate everything before touching the database.
    final workspaceList = _list(decoded['workspaces']);
    final itemList = _list(decoded['items']).map(ContentItem.fromJson).toList();
    final attachmentList = [
      for (final entry in _list(decoded['attachments']))
        (
          AttachmentMeta.fromJson((entry as Map)['meta']),
          base64Decode(entry['data'] as String),
        ),
    ];

    var workspaceCount = 0;
    for (final entry in workspaceList) {
      if (entry is! Map || entry['id'] is! String) {
        throw const FormatException('Backup workspace is malformed.');
      }
      final mode = entry['mode'] == 'shared'
          ? WorkspaceMode.shared
          : WorkspaceMode.personal;
      repo.ensureWorkspace(
        id: entry['id'] as String,
        name: (entry['name'] as String?) ?? 'Restored workspace',
        mode: mode,
        profileId: mode == WorkspaceMode.personal ? profileId : null,
      );
      workspaceCount++;
    }
    for (final entry in _list(decoded['categories'])) {
      if (entry is Map && entry['ws'] is String && entry['path'] is String) {
        if (repo.workspace(entry['ws'] as String) != null) {
          repo.addCategory(entry['ws'] as String, entry['path'] as String);
        }
      }
    }
    var added = 0;
    var updated = 0;
    var conflicts = 0;
    for (final item in itemList) {
      if (repo.workspace(item.workspaceId) == null) continue;
      final outcome = repo.applyRemote(item);
      if (outcome.created) {
        added++;
      } else if (outcome.changed) {
        updated++;
      }
      conflicts += outcome.conflicts;
    }
    var attachmentCount = 0;
    for (final (meta, bytes) in attachmentList) {
      if (repo.workspace(meta.workspaceId) == null) continue;
      if (repo.importAttachment(meta, bytes)) attachmentCount++;
    }
    return RestoreSummary(
      workspaces: workspaceCount,
      itemsAdded: added,
      itemsUpdated: updated,
      attachments: attachmentCount,
      conflicts: conflicts,
    );
  }

  List<Object?> _list(Object? value) {
    if (value is! List)
      throw const FormatException('Backup section is malformed.');
    return value;
  }
}

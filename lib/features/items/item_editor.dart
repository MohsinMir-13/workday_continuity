import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../../app_services.dart';
import '../../data/content_repository.dart';
import '../../domain/content_item.dart';
import '../../platform/file_io.dart';
import '../../viewer/attachment_viewer.dart';
import '../../widgets/app_scope.dart';
import '../../widgets/common.dart';
import '../../widgets/dictation_button.dart';
import '../../brand.dart';

class ItemEditorScreen extends StatefulWidget {
  const ItemEditorScreen({super.key, required this.itemId});
  final String itemId;

  @override
  State<ItemEditorScreen> createState() => _ItemEditorScreenState();
}

class _ItemEditorScreenState extends State<ItemEditorScreen> {
  late AppServices _services;
  ContentItem? _item;
  bool _initialised = false;

  final _title = TextEditingController();
  final _body = TextEditingController();
  final _url = TextEditingController();
  final _tags = TextEditingController();
  late ContentKind _kind;
  late TaskState _state;
  late Priority _priority;
  late String _category;
  String? _parentId;
  DateTime? _due;
  List<String> _attachmentIds = [];

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_initialised) return;
    _initialised = true;
    final scope = AppScope.of(context);
    _services = scope.services;
    _load();
  }

  @override
  void dispose() {
    _title.dispose();
    _body.dispose();
    _url.dispose();
    _tags.dispose();
    super.dispose();
  }

  void _load() {
    final item = _services.repo.get(widget.itemId);
    _item = item;
    if (item == null) return;
    _title.text = item.title;
    _body.text = item.body;
    _url.text = item.url ?? '';
    _tags.text = item.tags.join(', ');
    _kind = item.kind;
    _state = item.state;
    _priority = item.priority;
    _category = item.category;
    _parentId = item.parentId;
    _due = item.dueAt;
    _attachmentIds = item.attachmentIds;
  }

  /// Writes any edits. Returns false if validation failed.
  bool _save() {
    final item = _item;
    if (item == null || item.deleted) return true;
    final tags = _tags.text
        .split(RegExp(r'[,\n]'))
        .map((t) => t.trim().replaceFirst('#', ''))
        .where((t) => t.isNotEmpty)
        .toList();
    final stateChanged = _state != item.state;
    try {
      _services.repo.update(item.id, {
        'title': _title.text.trim(),
        'body': _body.text,
        'kind': _kind.name,
        'state': _state.name,
        if (stateChanged)
          'completedAt': _state == TaskState.done
              ? DateTime.now().toUtc().millisecondsSinceEpoch
              : null,
        'priority': _priority.name,
        'category': _category,
        'parentId': _parentId,
        'dueAt': _due,
        'url': _url.text.trim().isEmpty ? null : _url.text.trim(),
        'tags': tags,
        'attachmentIds': _attachmentIds,
      });
      return true;
    } on FormatException catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('Not saved: ${error.message}')));
      }
      return false;
    }
  }

  Future<void> _addAttachments() async {
    final picked = await FileIo.pickFiles();
    final item = _item;
    if (picked.isEmpty || item == null) return;
    try {
      for (final file in picked) {
        final meta = _services.repo.addAttachment(
          workspaceId: item.workspaceId,
          name: file.name,
          mime: guessMime(file.name),
          bytes: file.bytes,
        );
        _attachmentIds = [..._attachmentIds, meta.id];
      }
      setState(() {});
    } on FormatException catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(error.message)));
      }
    }
  }

  void _previewAttachment(String id) {
    final meta = _services.repo.attachmentMeta(id);
    final Uint8List? bytes = _services.repo.attachmentBytes(id);
    if (meta == null || bytes == null) return;
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => AttachmentViewerScreen(meta: meta, bytes: bytes),
      ),
    );
  }

  Future<void> _exportAttachment(String id) async {
    final meta = _services.repo.attachmentMeta(id);
    final Uint8List? bytes = _services.repo.attachmentBytes(id);
    if (meta == null || bytes == null) return;
    final ok = await FileIo.saveFile(suggestedName: meta.name, bytes: bytes);
    if (ok && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'Saved a decrypted copy. It is no longer protected by $kAppName.',
          ),
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final item = _item;
    if (item == null) {
      return Scaffold(
        appBar: AppBar(title: const Text('Item')),
        body: const Center(child: Text('This item no longer exists.')),
      );
    }
    final scope = AppScope.of(context);
    final repo = _services.repo;
    final projects = repo
        .projects(item.workspaceId)
        .where((p) => p.id != item.id)
        .toList();
    final conflicts = repo.conflicts(itemId: item.id);
    final deleted = item.deleted;

    return PopScope(
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) _save();
      },
      child: Scaffold(
        appBar: AppBar(
          title: Text(labelForKind(_kind)),
          actions: [
            if (!deleted)
              IconButton(
                tooltip: 'Move to trash',
                icon: const Icon(Icons.delete_outline),
                onPressed: () {
                  _save();
                  repo.softDelete(item.id);
                  Navigator.of(context).pop();
                },
              ),
          ],
        ),
        body: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            if (deleted)
              Card(
                color: Theme.of(context).colorScheme.errorContainer,
                child: ListTile(
                  title: const Text('In trash'),
                  subtitle: const Text(
                    'Restore it, or erase its content. Erasing replicates to your '
                    'other devices; a blank placeholder remains so they stay in sync.',
                  ),
                  trailing: Wrap(
                    spacing: 4,
                    children: [
                      TextButton(
                        onPressed: () {
                          repo.restore(item.id);
                          setState(_load);
                        },
                        child: const Text('Restore'),
                      ),
                      TextButton(
                        onPressed: () {
                          repo.eraseDeleted(item.id);
                          Navigator.of(context).pop();
                        },
                        child: const Text('Erase'),
                      ),
                    ],
                  ),
                ),
              ),
            for (final conflict in conflicts) _conflictCard(conflict),
            TextField(
              controller: _title,
              enabled: !deleted,
              decoration: const InputDecoration(labelText: 'Title'),
              textCapitalization: TextCapitalization.sentences,
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _body,
              enabled: !deleted,
              minLines: 4,
              maxLines: 14,
              decoration: InputDecoration(
                labelText: 'Notes',
                alignLabelWithHint: true,
                border: const OutlineInputBorder(),
                suffixIcon: deleted
                    ? null
                    : Padding(
                        padding: const EdgeInsets.all(4),
                        child: DictationButton(
                          speech: scope.controller.speech,
                          controller: _body,
                        ),
                      ),
              ),
            ),
            const SizedBox(height: 16),
            Text('Convert to', style: Theme.of(context).textTheme.labelLarge),
            Wrap(
              spacing: 8,
              runSpacing: 4,
              children: [
                for (final kind in ContentKind.values)
                  ChoiceChip(
                    avatar: Icon(iconForKind(kind), size: 18),
                    label: Text(labelForKind(kind)),
                    selected: _kind == kind,
                    onSelected: deleted
                        ? null
                        : (_) => setState(() => _kind = kind),
                  ),
              ],
            ),
            const SizedBox(height: 16),
            Wrap(
              spacing: 8,
              runSpacing: 4,
              children: [
                for (final state in TaskState.values)
                  ChoiceChip(
                    label: Text(labelForState(state)),
                    selected: _state == state,
                    onSelected: deleted
                        ? null
                        : (_) => setState(() => _state = state),
                  ),
              ],
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              children: [
                for (final p in Priority.values)
                  ChoiceChip(
                    label: Text(labelForPriority(p)),
                    selected: _priority == p,
                    onSelected: deleted
                        ? null
                        : (_) => setState(() => _priority = p),
                  ),
              ],
            ),
            const SizedBox(height: 16),
            CategoryField(
              value: _category,
              options: repo.categories(item.workspaceId),
              onChanged: (value) => _category = value,
            ),
            const SizedBox(height: 12),
            InputDecorator(
              decoration: const InputDecoration(
                labelText: 'Project',
                prefixIcon: Icon(Icons.folder_outlined),
              ),
              child: DropdownButtonHideUnderline(
                child: DropdownButton<String>(
                  isExpanded: true,
                  value: projects.any((p) => p.id == _parentId)
                      ? _parentId!
                      : '',
                  items: [
                    const DropdownMenuItem(value: '', child: Text('None')),
                    for (final p in projects)
                      DropdownMenuItem(
                        value: p.id,
                        child: Text(p.displayTitle),
                      ),
                  ],
                  onChanged: deleted
                      ? null
                      : (value) => setState(
                          () => _parentId = (value == null || value.isEmpty)
                              ? null
                              : value,
                        ),
                ),
              ),
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton.icon(
                    icon: const Icon(Icons.event),
                    label: Text(_due == null ? 'No date' : formatDue(_due!)),
                    onPressed: deleted
                        ? null
                        : () async {
                            final picked = await pickDateTime(
                              context,
                              initial: _due,
                            );
                            if (picked != null) setState(() => _due = picked);
                          },
                  ),
                ),
                if (_due != null)
                  IconButton(
                    tooltip: 'Clear date',
                    onPressed: () => setState(() => _due = null),
                    icon: const Icon(Icons.clear),
                  ),
              ],
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _tags,
              enabled: !deleted,
              decoration: const InputDecoration(
                labelText: 'Tags',
                helperText: 'Comma-separated',
                prefixIcon: Icon(Icons.sell_outlined),
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _url,
              enabled: !deleted,
              keyboardType: TextInputType.url,
              decoration: InputDecoration(
                labelText: 'Link',
                prefixIcon: const Icon(Icons.link),
                suffixIcon: IconButton(
                  tooltip: 'Open in browser',
                  icon: const Icon(Icons.open_in_new),
                  onPressed: () async {
                    final opened = await FileIo.openWebLink(_url.text);
                    if (!opened && context.mounted) {
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(
                          content: Text(
                            'Only http and https links can be opened.',
                          ),
                        ),
                      );
                    }
                  },
                ),
              ),
            ),
            const SizedBox(height: 16),
            Text('Attachments', style: Theme.of(context).textTheme.labelLarge),
            for (final id in _attachmentIds) _attachmentTile(id, deleted),
            if (!deleted)
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton.icon(
                  onPressed: _addAttachments,
                  icon: const Icon(Icons.attach_file),
                  label: const Text('Add attachment'),
                ),
              ),
            const SizedBox(height: 24),
            Text(
              'Created ${item.createdAt}  ·  Edited ${item.updatedAt}',
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ],
        ),
      ),
    );
  }

  Widget _attachmentTile(String id, bool deleted) {
    final meta = _services.repo.attachmentMeta(id);
    return ListTile(
      dense: true,
      leading: const Icon(Icons.insert_drive_file_outlined),
      onTap: meta == null ? null : () => _previewAttachment(id),
      title: Text(meta?.name ?? 'Attachment not synced yet'),
      subtitle: meta == null
          ? null
          : Text('${(meta.size / 1024).ceil()} KB · ${meta.mime}'),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (meta != null)
            IconButton(
              tooltip: 'Preview',
              icon: const Icon(Icons.visibility_outlined),
              onPressed: () => _previewAttachment(id),
            ),
          if (meta != null)
            IconButton(
              tooltip: 'Save a decrypted copy',
              icon: const Icon(Icons.download_outlined),
              onPressed: () => _exportAttachment(id),
            ),
          if (!deleted)
            IconButton(
              tooltip: 'Remove from this item',
              icon: const Icon(Icons.close),
              onPressed: () => setState(
                () => _attachmentIds = _attachmentIds
                    .where((a) => a != id)
                    .toList(),
              ),
            ),
        ],
      ),
    );
  }

  Widget _conflictCard(StoredConflict conflict) {
    String show(Object? value) => value is String ? value : '$value';
    return Card(
      color: Theme.of(context).colorScheme.tertiaryContainer,
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'Edited on two devices: ${conflict.field}',
              style: Theme.of(context).textTheme.titleSmall,
            ),
            const SizedBox(height: 8),
            const Text(
              'Kept (newer):',
              style: TextStyle(fontWeight: FontWeight.w600),
            ),
            Text(
              show(conflict.kept),
              maxLines: 6,
              overflow: TextOverflow.ellipsis,
            ),
            const SizedBox(height: 8),
            const Text(
              'Other version:',
              style: TextStyle(fontWeight: FontWeight.w600),
            ),
            Text(
              show(conflict.discarded),
              maxLines: 6,
              overflow: TextOverflow.ellipsis,
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              children: [
                FilledButton.tonal(
                  onPressed: () {
                    _save();
                    _services.repo.resolveConflict(
                      conflict.id,
                      useOtherVersion: false,
                    );
                    setState(_load);
                  },
                  child: const Text('Keep current'),
                ),
                FilledButton.tonal(
                  onPressed: () {
                    _save();
                    _services.repo.resolveConflict(
                      conflict.id,
                      useOtherVersion: true,
                    );
                    setState(_load);
                  },
                  child: const Text('Use other version'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

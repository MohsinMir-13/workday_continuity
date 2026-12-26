import 'package:flutter/material.dart';

import '../../capture/capture_parser.dart';
import '../../domain/content_item.dart';
import '../../platform/file_io.dart';
import '../../widgets/app_scope.dart';
import '../../widgets/common.dart';
import '../../widgets/dictation_button.dart';

/// Universal quick capture: type or dictate anything; the parser suggests a
/// kind, date, project and priority, all of which can be overridden.
class CaptureScreen extends StatefulWidget {
  const CaptureScreen({super.key, this.initialText, this.onSaved});
  final String? initialText;
  final VoidCallback? onSaved;

  @override
  State<CaptureScreen> createState() => _CaptureScreenState();
}

class _CaptureScreenState extends State<CaptureScreen> {
  final _text = TextEditingController();
  final _extraTags = TextEditingController();
  final List<PickedFile> _files = [];

  CaptureSuggestion? _suggestion;
  bool _fromVoice = false;
  ContentKind? _kindOverride;
  String? _categoryOverride;
  String? _projectOverride; // '' = explicitly none
  DateTime? _dueOverride;
  bool _dueCleared = false;
  Priority? _priorityOverride;
  bool _saving = false;
  bool _showDetails = false;

  @override
  void initState() {
    super.initState();
    if (widget.initialText != null) _text.text = widget.initialText!;
  }

  @override
  void dispose() {
    _text.dispose();
    _extraTags.dispose();
    super.dispose();
  }

  List<ProjectRef> _projects() {
    final services = AppScope.of(context).services;
    return [
      for (final p in services.repo.projects(services.activeWorkspaceId))
        ProjectRef(p.id, p.displayTitle),
    ];
  }

  void _reparse() {
    final head = _text.text.split('\n').first;
    setState(
      () => _suggestion = CaptureParser.parse(head, projects: _projects()),
    );
  }

  ContentKind get _kind {
    final suggestion = _suggestion;
    if (_kindOverride != null) return _kindOverride!;
    if (suggestion == null)
      return _files.isNotEmpty ? ContentKind.document : ContentKind.note;
    if (_fromVoice && suggestion.kind == ContentKind.note)
      return ContentKind.voiceNote;
    return suggestion.kind;
  }

  String get _category =>
      _categoryOverride ?? CaptureParser.defaultCategoryFor(_kind);
  DateTime? get _due =>
      _dueCleared ? null : (_dueOverride ?? _suggestion?.dueAt);
  Priority get _priority =>
      _priorityOverride ?? _suggestion?.priority ?? Priority.normal;

  Future<void> _attach() async {
    final picked = await FileIo.pickFiles();
    if (picked.isEmpty) return;
    setState(() => _files.addAll(picked));
  }

  Future<void> _save() async {
    final scope = AppScope.of(context);
    final services = scope.services;
    final repo = services.repo;
    final raw = _text.text.trim();
    if (raw.isEmpty && _files.isEmpty) return;
    setState(() => _saving = true);
    try {
      final lines = raw.split('\n');
      final suggestion =
          _suggestion ??
          CaptureParser.parse(lines.first, projects: _projects());
      final body = lines.skip(1).join('\n').trim();
      final workspaceId = services.activeWorkspaceId;
      var kind = _kind;
      if (_files.isNotEmpty && raw.isEmpty) kind = ContentKind.document;

      String? parentId = _projectOverride == null
          ? suggestion.projectId
          : _projectOverride;
      if (parentId == '') parentId = null;
      if (_projectOverride == null &&
          parentId == null &&
          suggestion.unmatchedProject != null) {
        parentId = repo
            .create(
              workspaceId: workspaceId,
              kind: ContentKind.project,
              title: suggestion.unmatchedProject!,
              category: 'Work/Projects',
              state: TaskState.pending,
            )
            .id;
      }

      final attachmentIds = <String>[
        for (final file in _files)
          repo
              .addAttachment(
                workspaceId: workspaceId,
                name: file.name,
                mime: guessMime(file.name),
                bytes: file.bytes,
              )
              .id,
      ];

      final tags = <String>[
        ...suggestion.tags,
        ..._extraTags.text
            .split(RegExp(r'[,\s]+'))
            .map((t) => t.replaceFirst('#', ''))
            .where((t) => t.isNotEmpty),
      ];
      var title = suggestion.title;
      if (title.isEmpty && _files.isNotEmpty) title = _files.first.name;
      final open =
          kind == ContentKind.task ||
          kind == ContentKind.reminder ||
          kind == ContentKind.grocery;

      if (kind == ContentKind.grocery && suggestion.groceryItems.length > 1) {
        for (final entry in suggestion.groceryItems) {
          repo.create(
            workspaceId: workspaceId,
            kind: ContentKind.grocery,
            title: entry,
            category: _category,
            tags: tags,
            state: TaskState.pending,
            parentId: parentId,
          );
        }
      } else {
        repo.create(
          workspaceId: workspaceId,
          kind: kind,
          title: title,
          body: body,
          category: _category,
          tags: tags,
          state: open ? TaskState.pending : TaskState.inbox,
          priority: _priority,
          dueAt: _due,
          url: suggestion.url,
          parentId: parentId,
          attachmentIds: attachmentIds,
        );
      }
      if (!mounted) return;
      _text.clear();
      _extraTags.clear();
      setState(() {
        _files.clear();
        _suggestion = null;
        _fromVoice = false;
        _kindOverride = null;
        _categoryOverride = null;
        _projectOverride = null;
        _dueOverride = null;
        _dueCleared = false;
        _priorityOverride = null;
        _showDetails = false;
      });
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('Saved')));
      widget.onSaved?.call();
    } on FormatException catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Could not save: ${error.message}')),
        );
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final scope = AppScope.of(context);
    final services = scope.services;
    final suggestion = _suggestion;
    final projects = _projects();
    final categories = services.repo.categories(services.activeWorkspaceId);
    const pickable = [
      ContentKind.task,
      ContentKind.note,
      ContentKind.grocery,
      ContentKind.idea,
      ContentKind.bookmark,
      ContentKind.reminder,
      ContentKind.document,
      ContentKind.voiceNote,
    ];
    final selectedProject = _projectOverride ?? suggestion?.projectId ?? '';
    final projectLabel = selectedProject.isNotEmpty
        ? projects
              .where((p) => p.id == selectedProject)
              .map((p) => p.title)
              .firstOrNull
        : (_projectOverride == null ? suggestion?.unmatchedProject : null);
    final tagPreview = {
      ...?suggestion?.tags,
      ..._extraTags.text
          .split(RegExp(r'[\s,]+'))
          .map((t) => t.replaceFirst(RegExp(r'^#+'), '').toLowerCase())
          .where((t) => t.isNotEmpty),
    };

    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        TextField(
          controller: _text,
          minLines: 3,
          maxLines: 10,
          autofocus: true,
          textCapitalization: TextCapitalization.sentences,
          decoration: const InputDecoration(
            hintText:
                'Capture anything: a task, groceries, an idea, a link…\n'
                'Try: "Tomorrow, call the supplier about the delayed materials '
                'and add it to the construction project"',
            border: OutlineInputBorder(),
          ),
          onChanged: (_) => _reparse(),
        ),
        const SizedBox(height: 8),
        Row(
          children: [
            DictationButton(
              speech: scope.controller.speech,
              controller: _text,
              onChanged: _reparse,
              onFinished: (_) => setState(() => _fromVoice = true),
            ),
            const SizedBox(width: 8),
            IconButton.filledTonal(
              tooltip: 'Attach a file (PDF, Word, Excel, …)',
              onPressed: _attach,
              icon: const Icon(Icons.attach_file),
            ),
            const Spacer(),
            FilledButton.icon(
              onPressed: _saving ? null : _save,
              icon: const Icon(Icons.check),
              label: const Text('Save'),
            ),
          ],
        ),
        if (_files.isNotEmpty)
          Wrap(
            spacing: 8,
            children: [
              for (final file in _files)
                InputChip(
                  avatar: const Icon(
                    Icons.insert_drive_file_outlined,
                    size: 18,
                  ),
                  label: Text(
                    '${file.name} · ${(file.bytes.length / 1024).ceil()} KB',
                  ),
                  onDeleted: () => setState(() => _files.remove(file)),
                ),
            ],
          ),
        const SizedBox(height: 12),
        // What will be saved, worked out from the text. Details stay hidden
        // unless the guess needs correcting, so capturing stays one step.
        _Summary(
          chips: [
            (iconForKind(_kind), labelForKind(_kind)),
            (Icons.folder_outlined, _category),
            if (_due != null) (Icons.event, formatDue(_due!)),
            if (projectLabel != null) (Icons.work_outline, projectLabel),
            if (_priority != Priority.normal)
              (Icons.flag_outlined, labelForPriority(_priority)),
            for (final tag in tagPreview) (Icons.sell_outlined, '#$tag'),
          ],
          expanded: _showDetails,
          onToggle: () => setState(() => _showDetails = !_showDetails),
        ),
        if (_showDetails) ...[
          const SizedBox(height: 16),
          Text('Type', style: Theme.of(context).textTheme.labelLarge),
          const SizedBox(height: 4),
          // One type per row, so the list reads top to bottom.
          Card(
            margin: EdgeInsets.zero,
            clipBehavior: Clip.antiAlias,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(12),
              side: BorderSide(
                color: Theme.of(context).colorScheme.outlineVariant,
              ),
            ),
            child: Column(
              children: [
                for (final kind in pickable)
                  ListTile(
                    dense: true,
                    visualDensity: VisualDensity.compact,
                    leading: Icon(iconForKind(kind)),
                    title: Text(labelForKind(kind)),
                    trailing: _kind == kind ? const Icon(Icons.check) : null,
                    selected: _kind == kind,
                    selectedTileColor: Theme.of(
                      context,
                    ).colorScheme.secondaryContainer,
                    onTap: () => setState(() => _kindOverride = kind),
                  ),
              ],
            ),
          ),
          const SizedBox(height: 16),
          CategoryField(
            key: ValueKey('cat-$_category'),
            value: _category,
            options: categories,
            onChanged: (value) => _categoryOverride = value,
          ),
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(
                child: OutlinedButton.icon(
                  icon: const Icon(Icons.event),
                  label: Text(_due == null ? 'No date' : formatDue(_due!)),
                  onPressed: () async {
                    final picked = await pickDateTime(context, initial: _due);
                    if (picked != null) {
                      setState(() {
                        _dueOverride = picked;
                        _dueCleared = false;
                      });
                    }
                  },
                ),
              ),
              if (_due != null)
                IconButton(
                  tooltip: 'Clear date',
                  onPressed: () => setState(() {
                    _dueCleared = true;
                    _dueOverride = null;
                  }),
                  icon: const Icon(Icons.clear),
                ),
            ],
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
                value: projects.any((p) => p.id == selectedProject)
                    ? selectedProject
                    : '',
                items: [
                  DropdownMenuItem(
                    value: '',
                    child: Text(
                      suggestion?.unmatchedProject != null &&
                              _projectOverride == null
                          ? 'New project: ${suggestion!.unmatchedProject}'
                          : 'None',
                    ),
                  ),
                  for (final p in projects)
                    DropdownMenuItem(value: p.id, child: Text(p.title)),
                ],
                onChanged: (value) =>
                    setState(() => _projectOverride = value ?? ''),
              ),
            ),
          ),
          const SizedBox(height: 12),
          Wrap(
            spacing: 8,
            children: [
              for (final p in Priority.values)
                ChoiceChip(
                  label: Text(labelForPriority(p)),
                  selected: _priority == p,
                  onSelected: (_) => setState(() => _priorityOverride = p),
                ),
            ],
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _extraTags,
            decoration: InputDecoration(
              labelText: 'Tags',
              helperText: suggestion != null && suggestion.tags.isNotEmpty
                  ? 'Also from text: ${suggestion.tags.map((t) => '#$t').join(' ')}'
                  : 'Separate with spaces or commas, or type #tag in the text',
              prefixIcon: const Icon(Icons.sell_outlined),
            ),
            onChanged: (_) => setState(() {}),
          ),
        ],
      ],
    );
  }
}

/// One line of small chips saying what will be saved, plus a Details toggle.
class _Summary extends StatelessWidget {
  const _Summary({
    required this.chips,
    required this.expanded,
    required this.onToggle,
  });

  final List<(IconData, String)> chips;
  final bool expanded;
  final VoidCallback onToggle;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Expanded(
          child: Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              for (final (icon, label) in chips)
                ActionChip(
                  visualDensity: VisualDensity.compact,
                  avatar: Icon(icon, size: 16),
                  label: Text(label),
                  labelStyle: theme.textTheme.labelMedium,
                  onPressed: onToggle,
                ),
            ],
          ),
        ),
        TextButton.icon(
          onPressed: onToggle,
          icon: Icon(expanded ? Icons.expand_less : Icons.tune),
          label: Text(expanded ? 'Hide' : 'Details'),
        ),
      ],
    );
  }
}

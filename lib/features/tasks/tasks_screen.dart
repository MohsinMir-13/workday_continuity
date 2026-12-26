import 'package:flutter/material.dart';

import '../../capture/capture_parser.dart';
import '../../data/content_repository.dart';
import '../../domain/content_item.dart';
import '../../widgets/app_scope.dart';
import '../../widgets/common.dart';
import '../items/item_list_view.dart';

enum _Filter { open, today, upcoming, inbox, done }

class TasksScreen extends StatefulWidget {
  const TasksScreen({super.key});
  @override
  State<TasksScreen> createState() => _TasksScreenState();
}

class _TasksScreenState extends State<TasksScreen> {
  _Filter _filter = _Filter.open;
  final Set<ContentKind> _kinds = {
    ContentKind.task,
    ContentKind.reminder,
    ContentKind.grocery,
  };
  final _quickAdd = TextEditingController();

  @override
  void dispose() {
    _quickAdd.dispose();
    super.dispose();
  }

  ItemQuery _query(String workspaceId) {
    final now = DateTime.now();
    final tomorrow = DateTime(now.year, now.month, now.day + 1);
    const finished = {TaskState.done, TaskState.archived};
    return switch (_filter) {
      _Filter.open => ItemQuery(
        workspaceId: workspaceId,
        kinds: _kinds,
        excludeStates: finished,
        order: ItemOrder.dueAsc,
      ),
      _Filter.today => ItemQuery(
        workspaceId: workspaceId,
        kinds: _kinds,
        excludeStates: finished,
        dueBefore: tomorrow,
        order: ItemOrder.dueAsc,
      ),
      _Filter.upcoming => ItemQuery(
        workspaceId: workspaceId,
        kinds: _kinds,
        excludeStates: finished,
        dueFrom: tomorrow,
        order: ItemOrder.dueAsc,
      ),
      _Filter.inbox => ItemQuery(
        workspaceId: workspaceId,
        states: {TaskState.inbox},
        order: ItemOrder.createdDesc,
      ),
      _Filter.done => ItemQuery(
        workspaceId: workspaceId,
        kinds: _kinds,
        states: finished,
      ),
    };
  }

  void _add(String text) {
    final raw = text.trim();
    if (raw.isEmpty) return;
    final services = AppScope.of(context).services;
    final workspaceId = services.activeWorkspaceId;
    final projects = [
      for (final p in services.repo.projects(workspaceId))
        ProjectRef(p.id, p.displayTitle),
    ];
    final parsed = CaptureParser.parse(raw, projects: projects);
    final kind =
        parsed.kind == ContentKind.note ||
            parsed.kind == ContentKind.voiceNote ||
            parsed.kind == ContentKind.idea
        ? ContentKind.task
        : parsed.kind;
    if (kind == ContentKind.grocery && parsed.groceryItems.length > 1) {
      for (final entry in parsed.groceryItems) {
        services.repo.create(
          workspaceId: workspaceId,
          kind: ContentKind.grocery,
          title: entry,
          category: 'Groceries',
          state: TaskState.pending,
        );
      }
    } else {
      services.repo.create(
        workspaceId: workspaceId,
        kind: kind,
        title: parsed.title.isEmpty ? raw : parsed.title,
        category: CaptureParser.defaultCategoryFor(kind),
        tags: parsed.tags,
        state: TaskState.pending,
        priority: parsed.priority,
        dueAt: parsed.dueAt,
        url: parsed.url,
        parentId: parsed.projectId,
      );
    }
    _quickAdd.clear();
  }

  @override
  Widget build(BuildContext context) => Column(
    children: [
      Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
        child: TextField(
          controller: _quickAdd,
          textInputAction: TextInputAction.done,
          decoration: InputDecoration(
            hintText: 'Add a task, e.g. "Call Sam tomorrow 3pm"',
            prefixIcon: const Icon(Icons.add),
            suffixIcon: IconButton(
              tooltip: 'Add',
              icon: const Icon(Icons.keyboard_return),
              onPressed: () => _add(_quickAdd.text),
            ),
            border: const OutlineInputBorder(),
          ),
          onSubmitted: _add,
        ),
      ),
      SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
        child: Row(
          children: [
            for (final f in _Filter.values)
              Padding(
                padding: const EdgeInsets.only(right: 8),
                child: ChoiceChip(
                  label: Text(switch (f) {
                    _Filter.open => 'Open',
                    _Filter.today => 'Today & overdue',
                    _Filter.upcoming => 'Upcoming',
                    _Filter.inbox => 'Inbox',
                    _Filter.done => 'Done',
                  }),
                  selected: _filter == f,
                  onSelected: (_) => setState(() => _filter = f),
                ),
              ),
            const SizedBox(width: 8),
            for (final kind in const [
              ContentKind.task,
              ContentKind.reminder,
              ContentKind.grocery,
            ])
              Padding(
                padding: const EdgeInsets.only(right: 8),
                child: FilterChip(
                  avatar: Icon(iconForKind(kind), size: 16),
                  label: Text(labelForKind(kind)),
                  selected: _kinds.contains(kind),
                  onSelected: _filter == _Filter.inbox
                      ? null
                      : (on) => setState(() {
                          if (on) {
                            _kinds.add(kind);
                          } else if (_kinds.length > 1) {
                            _kinds.remove(kind);
                          }
                        }),
                ),
              ),
          ],
        ),
      ),
      Expanded(
        child: ItemListView(
          queryBuilder: _query,
          emptyMessage: _filter == _Filter.inbox
              ? 'Inbox is empty. Captured items that need sorting appear here.'
              : 'No items match.',
        ),
      ),
    ],
  );
}

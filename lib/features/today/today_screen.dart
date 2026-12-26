import 'package:flutter/material.dart';
import 'package:intl/intl.dart';

import '../../data/content_repository.dart';
import '../../domain/content_item.dart';
import '../../widgets/app_scope.dart';
import '../../widgets/dictation_button.dart';
import '../items/item_list_view.dart';

class TodayScreen extends StatelessWidget {
  const TodayScreen({super.key, required this.onOpenTasks});
  final VoidCallback onOpenTasks;

  @override
  Widget build(BuildContext context) {
    final now = DateTime.now();
    final tomorrow = DateTime(now.year, now.month, now.day + 1);
    const finished = {TaskState.done, TaskState.archived};
    return DataBuilder(
      builder: (context, services) {
        final ws = services.activeWorkspaceId;
        final inbox = services.repo.count(
          ItemQuery(workspaceId: ws, states: {TaskState.inbox}),
        );
        return ListView(
          padding: const EdgeInsets.all(16),
          children: [
            Text(
              DateFormat.yMMMMEEEEd().format(now),
              style: Theme.of(context).textTheme.headlineSmall,
            ),
            const SizedBox(height: 4),
            Text('Workspace: ${services.activeWorkspace?.name ?? ''}'),
            const SizedBox(height: 16),
            Text(
              'Due today and overdue',
              style: Theme.of(context).textTheme.titleMedium,
            ),
            Card(
              child: ItemListView(
                shrinkWrap: true,
                emptyMessage: 'Nothing due. Enjoy the quiet.',
                queryBuilder: (id) => ItemQuery(
                  workspaceId: id,
                  kinds: {ContentKind.task, ContentKind.reminder},
                  excludeStates: finished,
                  dueBefore: tomorrow,
                  order: ItemOrder.dueAsc,
                ),
              ),
            ),
            const SizedBox(height: 8),
            if (inbox > 0)
              Card(
                child: ListTile(
                  leading: const Icon(Icons.inbox_outlined),
                  title: Text(
                    '$inbox item${inbox == 1 ? '' : 's'} in your inbox',
                  ),
                  subtitle: const Text('Captured but not sorted yet'),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: onOpenTasks,
                ),
              ),
            const SizedBox(height: 8),
            _DailyLogCard(key: ValueKey('log-$ws-${now.day}')),
          ],
        );
      },
    );
  }
}

/// One work-log entry per day, created on first save.
class _DailyLogCard extends StatefulWidget {
  const _DailyLogCard({super.key});
  @override
  State<_DailyLogCard> createState() => _DailyLogCardState();
}

class _DailyLogCardState extends State<_DailyLogCard> {
  final _text = TextEditingController();
  String? _itemId;
  bool _loaded = false;
  String _savedText = '';

  String get _key =>
      'Work log ${DateFormat('yyyy-MM-dd').format(DateTime.now())}';

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_loaded) return;
    _loaded = true;
    final services = AppScope.of(context).services;
    final existing = services.repo
        .query(
          ItemQuery(
            workspaceId: services.activeWorkspaceId,
            kinds: {ContentKind.dailyLog},
            text: _key,
          ),
        )
        .where((i) => i.title == _key)
        .toList();
    if (existing.isNotEmpty) {
      _itemId = existing.first.id;
      _text.text = existing.first.body;
      _savedText = existing.first.body;
    }
  }

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  void _save() {
    final services = AppScope.of(context).services;
    final id = _itemId;
    if (id == null) {
      _itemId = services.repo
          .create(
            workspaceId: services.activeWorkspaceId,
            kind: ContentKind.dailyLog,
            title: _key,
            body: _text.text,
            category: 'Work',
            tags: const ['daily-log'],
            state: TaskState.done,
          )
          .id;
    } else {
      services.repo.update(id, {'body': _text.text});
    }
    setState(() => _savedText = _text.text);
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(const SnackBar(content: Text('Work log saved')));
  }

  @override
  Widget build(BuildContext context) => Card(
    child: Padding(
      padding: const EdgeInsets.all(12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'Daily work log',
            style: Theme.of(context).textTheme.titleMedium,
          ),
          const SizedBox(height: 8),
          TextField(
            controller: _text,
            minLines: 3,
            maxLines: 10,
            decoration: const InputDecoration(
              hintText: 'What did you complete today? What is next?',
              border: OutlineInputBorder(),
            ),
            onChanged: (_) => setState(() {}),
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              DictationButton(
                speech: AppScope.of(context).controller.speech,
                controller: _text,
                onChanged: () => setState(() {}),
              ),
              const Spacer(),
              FilledButton(
                onPressed: _text.text == _savedText ? null : _save,
                child: const Text('Save log'),
              ),
            ],
          ),
        ],
      ),
    ),
  );
}

import 'package:flutter/material.dart';

import '../../domain/content_item.dart';
import '../../widgets/app_scope.dart';
import '../../widgets/common.dart';
import 'item_editor.dart';

bool _isCheckable(ContentKind kind) =>
    kind == ContentKind.task ||
    kind == ContentKind.reminder ||
    kind == ContentKind.grocery;

class ItemTile extends StatelessWidget {
  const ItemTile({super.key, required this.item});
  final ContentItem item;

  @override
  Widget build(BuildContext context) {
    final services = AppScope.of(context).services;
    final theme = Theme.of(context);
    final due = item.dueAt;
    final overdue = due != null && !item.isDone && due.isBefore(DateTime.now());
    final details = <String>[
      labelForKind(item.kind),
      if (item.category != kDefaultCategory) item.category,
      if (due != null) formatDue(due),
      if (item.tags.isNotEmpty) item.tags.map((t) => '#$t').join(' '),
    ];
    return ListTile(
      leading: _isCheckable(item.kind)
          ? Checkbox(
              value: item.isDone,
              onChanged: (checked) => services.repo.setState(
                item.id,
                checked == true ? TaskState.done : TaskState.pending,
              ),
            )
          : Icon(iconForKind(item.kind)),
      title: Text(
        item.displayTitle,
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
        style: item.isDone
            ? TextStyle(
                decoration: TextDecoration.lineThrough,
                color: theme.colorScheme.outline,
              )
            : null,
      ),
      subtitle: Text(
        details.join(' · '),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: overdue ? TextStyle(color: theme.colorScheme.error) : null,
      ),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (item.attachmentIds.isNotEmpty)
            const Icon(Icons.attach_file, size: 18),
          if (item.priority == Priority.urgent)
            Icon(Icons.priority_high, color: theme.colorScheme.error)
          else if (item.priority == Priority.high)
            Icon(
              Icons.arrow_upward,
              color: theme.colorScheme.tertiary,
              size: 18,
            ),
        ],
      ),
      onTap: () => Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) => ItemEditorScreen(itemId: item.id),
        ),
      ),
    );
  }
}

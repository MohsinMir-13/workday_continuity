import 'package:flutter/material.dart';

import '../../domain/content_item.dart';
import '../../widgets/app_scope.dart';
import '../../widgets/common.dart';
import 'item_editor.dart';

bool _isCheckable(ContentKind kind) =>
    kind == ContentKind.task ||
    kind == ContentKind.reminder ||
    kind == ContentKind.grocery;

Color _seedForKind(ContentKind kind) => switch (kind) {
  ContentKind.task => Colors.indigo,
  ContentKind.note => Colors.amber,
  ContentKind.grocery => Colors.green,
  ContentKind.idea => Colors.purple,
  ContentKind.bookmark => Colors.blue,
  ContentKind.document => Colors.blueGrey,
  ContentKind.voiceNote => Colors.pink,
  ContentKind.reminder => Colors.orange,
  ContentKind.dailyLog => Colors.teal,
  ContentKind.project => Colors.brown,
};

final _schemes = <(ContentKind, Brightness), ColorScheme>{};

/// A colour family per kind that suits the current light or dark theme.
ColorScheme schemeForKind(ContentKind kind, Brightness brightness) =>
    _schemes.putIfAbsent(
      (kind, brightness),
      () => ColorScheme.fromSeed(
        seedColor: _seedForKind(kind),
        brightness: brightness,
      ),
    );

/// A poster-style card: coloured header with the kind, the title, a preview
/// of the body and a footer with due date, tags and markers.
class ItemCard extends StatelessWidget {
  const ItemCard({super.key, required this.item});
  final ContentItem item;

  @override
  Widget build(BuildContext context) {
    final services = AppScope.of(context).services;
    final theme = Theme.of(context);
    final kindScheme = schemeForKind(item.kind, theme.brightness);
    final due = item.dueAt;
    final overdue = due != null && !item.isDone && due.isBefore(DateTime.now());
    final preview = item.body.trim().isNotEmpty
        ? item.body.trim()
        : (item.url ?? '');

    return Card(
      clipBehavior: Clip.antiAlias,
      margin: EdgeInsets.zero,
      color: kindScheme.surfaceContainerHigh,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(color: kindScheme.outlineVariant),
      ),
      child: InkWell(
        onTap: () => Navigator.of(context).push(
          MaterialPageRoute<void>(
            builder: (_) => ItemEditorScreen(itemId: item.id),
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Container(
              color: kindScheme.primaryContainer,
              padding: const EdgeInsets.fromLTRB(12, 6, 4, 6),
              child: Row(
                children: [
                  Icon(
                    iconForKind(item.kind),
                    size: 18,
                    color: kindScheme.onPrimaryContainer,
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      labelForKind(item.kind),
                      style: theme.textTheme.labelMedium?.copyWith(
                        color: kindScheme.onPrimaryContainer,
                      ),
                    ),
                  ),
                  if (item.priority == Priority.urgent)
                    Icon(
                      Icons.priority_high,
                      size: 18,
                      color: theme.colorScheme.error,
                    )
                  else if (item.priority == Priority.high)
                    Icon(
                      Icons.arrow_upward,
                      size: 18,
                      color: kindScheme.onPrimaryContainer,
                    ),
                  if (_isCheckable(item.kind))
                    SizedBox(
                      height: 28,
                      child: Checkbox(
                        visualDensity: VisualDensity.compact,
                        value: item.isDone,
                        onChanged: (checked) => services.repo.setState(
                          item.id,
                          checked == true ? TaskState.done : TaskState.pending,
                        ),
                      ),
                    )
                  else
                    const SizedBox(width: 8),
                ],
              ),
            ),
            Expanded(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(12, 10, 12, 0),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      item.displayTitle,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.w600,
                        decoration: item.isDone
                            ? TextDecoration.lineThrough
                            : null,
                      ),
                    ),
                    if (preview.isNotEmpty) ...[
                      const SizedBox(height: 6),
                      Expanded(
                        child: Text(
                          preview,
                          overflow: TextOverflow.fade,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: theme.colorScheme.onSurfaceVariant,
                          ),
                        ),
                      ),
                    ] else
                      const Spacer(),
                  ],
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 6, 12, 10),
              child: Row(
                children: [
                  if (due != null) ...[
                    Icon(
                      Icons.event,
                      size: 14,
                      color: overdue
                          ? theme.colorScheme.error
                          : theme.colorScheme.onSurfaceVariant,
                    ),
                    const SizedBox(width: 4),
                    Text(
                      formatDue(due),
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: overdue ? theme.colorScheme.error : null,
                      ),
                    ),
                    const SizedBox(width: 8),
                  ],
                  Expanded(
                    child: Text(
                      item.tags.map((t) => '#$t').join(' '),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: kindScheme.primary,
                      ),
                    ),
                  ),
                  if (item.attachmentIds.isNotEmpty)
                    Icon(
                      Icons.attach_file,
                      size: 14,
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Cards laid out in as many columns as fit. Not scrollable itself, so it can
/// sit inside a folder or a list.
class ItemCardGrid extends StatelessWidget {
  const ItemCardGrid({super.key, required this.items});
  final List<ContentItem> items;

  @override
  Widget build(BuildContext context) => GridView.builder(
    shrinkWrap: true,
    physics: const NeverScrollableScrollPhysics(),
    padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
    gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
      maxCrossAxisExtent: 260,
      mainAxisExtent: 190,
      crossAxisSpacing: 12,
      mainAxisSpacing: 12,
    ),
    itemCount: items.length,
    itemBuilder: (context, index) => ItemCard(item: items[index]),
  );
}

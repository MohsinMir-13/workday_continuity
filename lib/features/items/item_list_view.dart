import 'package:flutter/material.dart';

import '../../data/content_repository.dart';
import '../../widgets/app_scope.dart';
import 'item_tile.dart';

/// Live list for a query; rebuilds when stored content changes.
class ItemListView extends StatelessWidget {
  const ItemListView({
    super.key,
    required this.queryBuilder,
    this.emptyMessage = 'Nothing here yet.',
    this.shrinkWrap = false,
  });

  final ItemQuery Function(String workspaceId) queryBuilder;
  final String emptyMessage;
  final bool shrinkWrap;

  @override
  Widget build(BuildContext context) => DataBuilder(
    builder: (context, services) {
      final items = services.repo.query(
        queryBuilder(services.activeWorkspaceId),
      );
      if (items.isEmpty) {
        return Padding(
          padding: const EdgeInsets.all(32),
          child: Center(child: Text(emptyMessage, textAlign: TextAlign.center)),
        );
      }
      return ListView.separated(
        shrinkWrap: shrinkWrap,
        physics: shrinkWrap ? const NeverScrollableScrollPhysics() : null,
        itemCount: items.length,
        separatorBuilder: (_, __) => const Divider(height: 1),
        itemBuilder: (context, index) => ItemTile(item: items[index]),
      );
    },
  );
}

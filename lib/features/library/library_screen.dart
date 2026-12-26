import 'package:flutter/material.dart';

import '../../data/content_repository.dart';
import '../../domain/content_item.dart';
import '../../widgets/app_scope.dart';
import '../../widgets/common.dart';
import '../items/item_card.dart';
import 'categories_screen.dart';

/// Browse everything that has been captured, one step at a time: the first
/// page shows only the top-level categories; opening one shows its
/// subcategories and its items as cards. Searching or opening Trash shows one
/// flat grid of cards instead.
class LibraryScreen extends StatefulWidget {
  const LibraryScreen({super.key});
  @override
  State<LibraryScreen> createState() => _LibraryScreenState();
}

class _LibraryScreenState extends State<LibraryScreen> {
  final _search = TextEditingController();
  ContentKind? _kind;
  bool _trash = false;

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  String get _query => _search.text.replaceAll('#', ' ').trim();

  @override
  Widget build(BuildContext context) {
    return DataBuilder(
      builder: (context, services) {
        final workspaceId = services.activeWorkspaceId;
        final items = services.repo.query(
          ItemQuery(
            workspaceId: workspaceId,
            kinds: _kind == null ? null : {_kind!},
            text: _query,
            onlyDeleted: _trash,
          ),
        );
        final flat = _trash || _query.isNotEmpty;
        final root = CategoryNode.build(
          services.repo.categories(workspaceId),
          items,
        );

        return CustomScrollView(
          slivers: [
            SliverToBoxAdapter(child: _toolbar(context)),
            if (flat)
              ..._flatResults(context, items)
            else
              ..._categoryPage(context, root, kind: _kind),
            const SliverToBoxAdapter(child: SizedBox(height: 88)),
          ],
        );
      },
    );
  }

  Widget _toolbar(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(16, 12, 8, 8),
    child: Row(
      children: [
        Expanded(
          child: TextField(
            controller: _search,
            decoration: InputDecoration(
              hintText: 'Search everything',
              prefixIcon: const Icon(Icons.search),
              suffixIcon: _search.text.isEmpty
                  ? null
                  : IconButton(
                      icon: const Icon(Icons.clear),
                      onPressed: () => setState(_search.clear),
                    ),
              border: const OutlineInputBorder(),
              isDense: true,
            ),
            onChanged: (_) => setState(() {}),
          ),
        ),
        const SizedBox(width: 4),
        PopupMenuButton<ContentKind?>(
          tooltip: 'Show only one type',
          icon: Badge(
            isLabelVisible: _kind != null,
            smallSize: 8,
            child: Icon(
              _kind == null ? Icons.filter_list : iconForKind(_kind!),
            ),
          ),
          onSelected: (kind) => setState(() => _kind = kind),
          itemBuilder: (_) => [
            CheckedPopupMenuItem(
              value: null,
              checked: _kind == null,
              child: const Text('All types'),
            ),
            const PopupMenuDivider(),
            for (final kind in ContentKind.values)
              CheckedPopupMenuItem(
                value: kind,
                checked: _kind == kind,
                child: Text(labelForKind(kind)),
              ),
          ],
        ),
        IconButton(
          tooltip: _trash ? 'Leave Trash' : 'Trash',
          isSelected: _trash,
          icon: const Icon(Icons.delete_outline),
          selectedIcon: const Icon(Icons.delete),
          onPressed: () => setState(() => _trash = !_trash),
        ),
        IconButton(
          tooltip: 'Manage categories',
          icon: const Icon(Icons.account_tree_outlined),
          onPressed: () => Navigator.of(context).push(
            MaterialPageRoute<void>(builder: (_) => const CategoriesScreen()),
          ),
        ),
      ],
    ),
  );

  List<Widget> _flatResults(BuildContext context, List<ContentItem> items) {
    if (items.isEmpty) {
      return [
        SliverToBoxAdapter(
          child: _empty(
            _trash ? 'Trash is empty.' : 'No matches for "$_query".',
          ),
        ),
      ];
    }
    return [
      SliverToBoxAdapter(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
          child: Text(
            _trash
                ? '${items.length} in Trash'
                : '${items.length} ${items.length == 1 ? 'match' : 'matches'}',
            style: Theme.of(context).textTheme.labelLarge,
          ),
        ),
      ),
      SliverToBoxAdapter(child: ItemCardGrid(items: items)),
    ];
  }
}

/// The contents of one category page: its subcategories as tiles, then the
/// items filed directly in it as cards. Used for the Library's first page
/// (the root) and for every category page opened from it.
List<Widget> _categoryPage(
  BuildContext context,
  CategoryNode node, {
  ContentKind? kind,
}) {
  final theme = Theme.of(context);
  // With a type filter on, categories with nothing of that type are hidden.
  final subcategories = node.children
      .where((c) => kind == null || c.total > 0)
      .toList();
  if (subcategories.isEmpty && node.items.isEmpty) {
    return [
      SliverToBoxAdapter(
        child: _empty(
          node.path.isEmpty
              ? (kind == null
                    ? 'Nothing captured yet.'
                    : 'Nothing of this type yet.')
              : 'This category is empty.',
        ),
      ),
    ];
  }
  return [
    if (subcategories.isNotEmpty)
      SliverPadding(
        padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
        sliver: SliverGrid.builder(
          gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
            maxCrossAxisExtent: 220,
            mainAxisExtent: 96,
            crossAxisSpacing: 12,
            mainAxisSpacing: 12,
          ),
          itemCount: subcategories.length,
          itemBuilder: (context, index) => _CategoryTile(
            node: subcategories[index],
            onOpen: () => Navigator.of(context).push(
              MaterialPageRoute<void>(
                builder: (_) =>
                    CategoryPage(path: subcategories[index].path, kind: kind),
              ),
            ),
          ),
        ),
      ),
    if (node.items.isNotEmpty) ...[
      if (subcategories.isNotEmpty)
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
            child: Text(
              node.path.isEmpty ? 'Items' : 'In ${node.name}',
              style: theme.textTheme.labelLarge,
            ),
          ),
        ),
      SliverToBoxAdapter(child: ItemCardGrid(items: node.items)),
    ],
  ];
}

Widget _empty(String message) => Padding(
  padding: const EdgeInsets.all(32),
  child: Center(child: Text(message, textAlign: TextAlign.center)),
);

/// A category opened from the Library: its own page, one level deeper.
class CategoryPage extends StatelessWidget {
  const CategoryPage({super.key, required this.path, this.kind});

  final String path;
  final ContentKind? kind;

  @override
  Widget build(BuildContext context) {
    final parts = path.split('/');
    return Scaffold(
      appBar: AppBar(
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(parts.last),
            if (parts.length > 1)
              Text(
                parts.sublist(0, parts.length - 1).join(' › '),
                style: Theme.of(context).textTheme.labelMedium,
              ),
          ],
        ),
      ),
      body: DataBuilder(
        builder: (context, services) {
          final workspaceId = services.activeWorkspaceId;
          final root = CategoryNode.build(
            services.repo.categories(workspaceId),
            services.repo.query(
              ItemQuery(
                workspaceId: workspaceId,
                kinds: kind == null ? null : {kind!},
                category: path,
              ),
            ),
          );
          final node = root.find(path) ?? CategoryNode(path);
          return Align(
            alignment: Alignment.topCenter,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 900),
              child: CustomScrollView(
                slivers: [
                  const SliverToBoxAdapter(child: SizedBox(height: 8)),
                  ..._categoryPage(context, node, kind: kind),
                  const SliverToBoxAdapter(child: SizedBox(height: 24)),
                ],
              ),
            ),
          );
        },
      ),
    );
  }
}

class _CategoryTile extends StatelessWidget {
  const _CategoryTile({required this.node, required this.onOpen});

  final CategoryNode node;
  final VoidCallback onOpen;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final subs = node.children.length;
    final details = [
      '${node.total} ${node.total == 1 ? 'item' : 'items'}',
      if (subs > 0) '$subs ${subs == 1 ? 'subcategory' : 'subcategories'}',
    ].join(' · ');
    return Card(
      margin: EdgeInsets.zero,
      clipBehavior: Clip.antiAlias,
      color: theme.colorScheme.surfaceContainerHigh,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(color: theme.colorScheme.outlineVariant),
      ),
      child: InkWell(
        onTap: onOpen,
        child: Padding(
          padding: const EdgeInsets.all(14),
          child: Row(
            children: [
              Container(
                width: 44,
                height: 44,
                decoration: BoxDecoration(
                  color: theme.colorScheme.primaryContainer,
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Icon(
                  node.path == kDefaultCategory
                      ? Icons.inbox_outlined
                      : Icons.folder_outlined,
                  color: theme.colorScheme.onPrimaryContainer,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      node.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.titleMedium,
                    ),
                    const SizedBox(height: 2),
                    Text(
                      details,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
              const Icon(Icons.chevron_right),
            ],
          ),
        ),
      ),
    );
  }
}

/// One category, with its subcategories and the items filed directly in it.
class CategoryNode {
  CategoryNode(this.path);

  final String path;
  final children = <CategoryNode>[];
  final items = <ContentItem>[];

  String get name => path.isEmpty ? '' : path.split('/').last;

  /// Items here and in every subcategory.
  int get total => items.length + children.fold(0, (n, c) => n + c.total);

  CategoryNode? find(String target) {
    if (path == target) return this;
    for (final child in children) {
      if (target == child.path || target.startsWith('${child.path}/')) {
        return child.find(target);
      }
    }
    return null;
  }

  /// Builds the tree from category paths and items. Every item's category is
  /// included even if it is not in [categories].
  static CategoryNode build(List<String> categories, List<ContentItem> items) {
    final root = CategoryNode('');
    final byPath = <String, CategoryNode>{'': root};

    CategoryNode ensure(String path) {
      final existing = byPath[path];
      if (existing != null) return existing;
      final slash = path.lastIndexOf('/');
      final parent = ensure(slash < 0 ? '' : path.substring(0, slash));
      final node = CategoryNode(path);
      parent.children.add(node);
      byPath[path] = node;
      return node;
    }

    for (final path in categories) {
      ensure(path);
    }
    for (final item in items) {
      ensure(item.category).items.add(item);
    }

    void sortTree(CategoryNode node) {
      node.children.sort((a, b) {
        // Unsorted goes last; everything else alphabetically.
        if (a.path == kDefaultCategory) return 1;
        if (b.path == kDefaultCategory) return -1;
        return a.name.toLowerCase().compareTo(b.name.toLowerCase());
      });
      node.children.forEach(sortTree);
    }

    sortTree(root);
    return root;
  }
}

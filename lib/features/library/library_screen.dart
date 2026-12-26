import 'package:flutter/material.dart';

import '../../data/content_repository.dart';
import '../../domain/content_item.dart';
import '../../widgets/app_scope.dart';
import '../../widgets/common.dart';
import '../items/item_card.dart';
import 'categories_screen.dart';

/// Browse everything that has been captured: categories as folders that open
/// and close, items as cards. Searching or opening Trash shows one flat grid.
class LibraryScreen extends StatefulWidget {
  const LibraryScreen({super.key});
  @override
  State<LibraryScreen> createState() => _LibraryScreenState();
}

class _LibraryScreenState extends State<LibraryScreen> {
  final _search = TextEditingController();
  final _open = <String>{};
  ContentKind? _kind;
  String? _tag;
  bool _trash = false;

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  bool get _filtered => _kind != null || _tag != null;

  @override
  Widget build(BuildContext context) {
    return DataBuilder(
      builder: (context, services) {
        final workspaceId = services.activeWorkspaceId;
        final tags = services.repo.tagCounts(workspaceId).entries.toList()
          ..sort((a, b) => b.value.compareTo(a.value));
        final items = services.repo.query(
          ItemQuery(
            workspaceId: workspaceId,
            kinds: _kind == null ? null : {_kind!},
            tag: _tag,
            text: _search.text,
            onlyDeleted: _trash,
          ),
        );
        final flat = _trash || _search.text.trim().isNotEmpty;

        return CustomScrollView(
          slivers: [
            SliverToBoxAdapter(child: _filters(context, tags)),
            const SliverToBoxAdapter(child: Divider(height: 1)),
            if (flat)
              ..._flatResults(context, items)
            else
              ..._folders(
                context,
                _FolderNode.build(services.repo.categories(workspaceId), items),
              ),
            const SliverToBoxAdapter(child: SizedBox(height: 88)),
          ],
        );
      },
    );
  }

  Widget _filters(BuildContext context, List<MapEntry<String, int>> tags) =>
      Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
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
              ),
              onChanged: (_) => setState(() {}),
            ),
          ),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
            child: Row(
              children: [
                Padding(
                  padding: const EdgeInsets.only(right: 8),
                  child: ChoiceChip(
                    label: const Text('All'),
                    selected: _kind == null,
                    onSelected: (_) => setState(() => _kind = null),
                  ),
                ),
                for (final kind in ContentKind.values)
                  Padding(
                    padding: const EdgeInsets.only(right: 8),
                    child: ChoiceChip(
                      avatar: Icon(iconForKind(kind), size: 16),
                      label: Text(labelForKind(kind)),
                      selected: _kind == kind,
                      onSelected: (_) => setState(() => _kind = kind),
                    ),
                  ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: Row(
              children: [
                PopupMenuButton<String>(
                  tooltip: 'Filter by tag',
                  onSelected: (value) =>
                      setState(() => _tag = value.isEmpty ? null : value),
                  itemBuilder: (_) => [
                    const PopupMenuItem(value: '', child: Text('All tags')),
                    for (final t in tags.take(40))
                      PopupMenuItem(
                        value: t.key,
                        child: Text('#${t.key} (${t.value})'),
                      ),
                  ],
                  child: Chip(
                    avatar: const Icon(Icons.sell_outlined, size: 16),
                    label: Text(_tag == null ? 'Tag' : '#$_tag'),
                    onDeleted: _tag == null
                        ? null
                        : () => setState(() => _tag = null),
                  ),
                ),
                const Spacer(),
                FilterChip(
                  avatar: const Icon(Icons.delete_outline, size: 16),
                  label: const Text('Trash'),
                  selected: _trash,
                  onSelected: (on) => setState(() => _trash = on),
                ),
                IconButton(
                  tooltip: 'Manage categories',
                  icon: const Icon(Icons.account_tree_outlined),
                  onPressed: () => Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (_) => const CategoriesScreen(),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
      );

  List<Widget> _flatResults(BuildContext context, List<ContentItem> items) {
    if (items.isEmpty) {
      return [
        SliverToBoxAdapter(
          child: _empty(
            _trash
                ? 'Trash is empty.'
                : 'No matches for "${_search.text.trim()}".',
          ),
        ),
      ];
    }
    return [
      SliverToBoxAdapter(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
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

  List<Widget> _folders(BuildContext context, _FolderNode root) {
    final visible = root.children
        .where((f) => !_filtered || f.total > 0)
        .toList();
    if (visible.isEmpty) {
      return [
        SliverToBoxAdapter(
          child: _empty(
            _filtered
                ? 'Nothing matches these filters.'
                : 'Nothing captured yet.',
          ),
        ),
      ];
    }
    return [
      SliverList.list(
        children: [for (final f in visible) _folderTile(context, f, 0)],
      ),
    ];
  }

  Widget _folderTile(BuildContext context, _FolderNode folder, int depth) {
    final theme = Theme.of(context);
    final open = _open.contains(folder.path);
    final subfolders = folder.children
        .where((f) => !_filtered || f.total > 0)
        .toList();
    return ExpansionTile(
      key: PageStorageKey('folder:${folder.path}'),
      initiallyExpanded: open,
      maintainState: true,
      shape: const Border(),
      collapsedShape: const Border(),
      tilePadding: EdgeInsets.only(left: 16.0 + depth * 20, right: 12),
      childrenPadding: EdgeInsets.only(left: depth * 20.0),
      onExpansionChanged: (expanded) => setState(
        () => expanded ? _open.add(folder.path) : _open.remove(folder.path),
      ),
      leading: Icon(
        open ? Icons.folder_open : Icons.folder,
        color: theme.colorScheme.primary,
      ),
      title: Text(folder.name, style: theme.textTheme.titleMedium),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Badge.count(
            count: folder.total,
            isLabelVisible: folder.total > 0,
            backgroundColor: theme.colorScheme.secondaryContainer,
            textColor: theme.colorScheme.onSecondaryContainer,
          ),
          const SizedBox(width: 12),
          AnimatedRotation(
            turns: open ? 0.25 : 0,
            duration: const Duration(milliseconds: 150),
            child: const Icon(Icons.chevron_right),
          ),
        ],
      ),
      children: [
        for (final sub in subfolders) _folderTile(context, sub, depth + 1),
        if (folder.items.isNotEmpty)
          ItemCardGrid(items: folder.items)
        else if (subfolders.isEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(56, 0, 16, 12),
            child: Align(
              alignment: Alignment.centerLeft,
              child: Text(
                'Empty folder',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ),
          ),
      ],
    );
  }

  Widget _empty(String message) => Padding(
    padding: const EdgeInsets.all(32),
    child: Center(child: Text(message, textAlign: TextAlign.center)),
  );
}

/// One category in the folder tree, with the items filed directly in it.
class _FolderNode {
  _FolderNode(this.path);

  final String path;
  final children = <_FolderNode>[];
  final items = <ContentItem>[];

  String get name => path.isEmpty ? '' : path.split('/').last;

  /// Items here and in every subfolder.
  int get total => items.length + children.fold(0, (n, c) => n + c.total);

  static _FolderNode build(List<String> categories, List<ContentItem> items) {
    final root = _FolderNode('');
    final byPath = <String, _FolderNode>{'': root};

    _FolderNode ensure(String path) {
      final existing = byPath[path];
      if (existing != null) return existing;
      final slash = path.lastIndexOf('/');
      final parent = ensure(slash < 0 ? '' : path.substring(0, slash));
      final node = _FolderNode(path);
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

    void sortTree(_FolderNode node) {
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

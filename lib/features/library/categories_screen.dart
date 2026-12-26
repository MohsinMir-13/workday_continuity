import 'package:flutter/material.dart';

import '../../data/content_repository.dart';
import '../../widgets/app_scope.dart';

class CategoriesScreen extends StatelessWidget {
  const CategoriesScreen({super.key});

  Future<String?> _ask(
    BuildContext context,
    String title, {
    String initial = '',
  }) {
    final controller = TextEditingController(text: initial);
    return showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(title),
        content: TextField(
          controller: controller,
          autofocus: true,
          decoration: const InputDecoration(
            helperText: 'Use / for subcategories',
          ),
          onSubmitted: (value) => Navigator.of(context).pop(value),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(controller.text),
            child: const Text('OK'),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('Categories')),
    floatingActionButton: FloatingActionButton.extended(
      icon: const Icon(Icons.add),
      label: const Text('Add category'),
      onPressed: () async {
        final services = AppScope.of(context).services;
        final name = await _ask(context, 'New category');
        if (name != null && name.trim().isNotEmpty) {
          services.repo.addCategory(services.activeWorkspaceId, name);
        }
      },
    ),
    body: DataBuilder(
      builder: (context, services) {
        final ws = services.activeWorkspaceId;
        final categories = services.repo.categories(ws);
        return ListView(
          children: [
            for (final path in categories)
              ListTile(
                contentPadding: EdgeInsets.only(
                  left: 16.0 + 20 * (path.split('/').length - 1),
                  right: 8,
                ),
                leading: const Icon(Icons.folder_outlined),
                title: Text(path.split('/').last),
                subtitle: Text(
                  '${services.repo.count(ItemQuery(workspaceId: ws, category: path))} items',
                ),
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    IconButton(
                      tooltip: 'Rename or move',
                      icon: const Icon(Icons.edit_outlined),
                      onPressed: () async {
                        final name = await _ask(
                          context,
                          'Rename category',
                          initial: path,
                        );
                        if (name != null &&
                            name.trim().isNotEmpty &&
                            name.trim() != path) {
                          services.repo.renameCategory(ws, path, name);
                        }
                      },
                    ),
                    IconButton(
                      tooltip: 'Remove from list (items keep their category)',
                      icon: const Icon(Icons.close),
                      onPressed: () => services.repo.removeCategory(ws, path),
                    ),
                  ],
                ),
              ),
            const SizedBox(height: 80),
          ],
        );
      },
    ),
  );
}

import 'package:flutter/material.dart';

import '../../widgets/app_scope.dart';
import '../items/item_editor.dart';

/// Lists items edited on two devices at once whose text could not be merged
/// automatically. Both versions are kept until you choose.
class ConflictsScreen extends StatelessWidget {
  const ConflictsScreen({super.key});

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('Edits to review')),
    body: DataBuilder(
      builder: (context, services) {
        final conflicts = services.repo.conflicts(
          workspaceId: services.activeWorkspaceId,
        );
        if (conflicts.isEmpty) {
          return const Center(child: Text('No conflicting edits.'));
        }
        return ListView(
          children: [
            for (final conflict in conflicts)
              ListTile(
                leading: const Icon(Icons.call_split),
                title: Text(
                  services.repo.get(conflict.itemId)?.displayTitle ??
                      '(missing item)',
                ),
                subtitle: Text('Both devices changed the ${conflict.field}'),
                trailing: const Icon(Icons.chevron_right),
                onTap: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => ItemEditorScreen(itemId: conflict.itemId),
                  ),
                ),
              ),
          ],
        );
      },
    ),
  );
}

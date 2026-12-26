import 'package:flutter/material.dart';

import '../../widgets/app_scope.dart';
import '../capture/capture_screen.dart';
import '../devices/devices_screen.dart';
import '../library/conflicts_screen.dart';
import '../library/library_screen.dart';
import '../settings/settings_screen.dart';
import '../tasks/tasks_screen.dart';
import '../today/today_screen.dart';

class HomeShell extends StatefulWidget {
  const HomeShell({super.key});
  @override
  State<HomeShell> createState() => _HomeShellState();
}

class _HomeShellState extends State<HomeShell> {
  // Tab order. Capture comes first and is where the app opens.
  static const _capture = 0;
  static const _today = 1;
  static const _tasks = 2;
  static const _library = 3;
  static const _devices = 4;
  static const _settings = 5;

  int _index = _capture;

  static const _destinations = [
    ('Capture', Icons.add_circle_outline, Icons.add_circle),
    ('Today', Icons.today_outlined, Icons.today),
    ('Tasks', Icons.checklist, Icons.checklist),
    ('Library', Icons.auto_stories_outlined, Icons.auto_stories),
    ('Devices', Icons.devices_outlined, Icons.devices),
    ('Settings', Icons.settings_outlined, Icons.settings),
  ];

  Widget _body() => switch (_index) {
    _capture => CaptureScreen(onSaved: () => setState(() => _index = _today)),
    _today => TodayScreen(onOpenTasks: () => setState(() => _index = _tasks)),
    _tasks => const TasksScreen(),
    _library => const LibraryScreen(),
    _devices => const DevicesScreen(),
    _ => const SettingsScreen(),
  };

  void _openQuickCapture() {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (context) => Scaffold(
          appBar: AppBar(title: const Text('Quick capture')),
          body: CaptureScreen(onSaved: () => Navigator.of(context).pop()),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final scope = AppScope.of(context);
    final wide = MediaQuery.sizeOf(context).width >= 800;

    final appBar = AppBar(
      title: DataBuilder(
        builder: (context, services) => Text(
          '${_destinations[_index].$1} · ${services.activeWorkspace?.name ?? ''}',
          overflow: TextOverflow.ellipsis,
        ),
      ),
      actions: [
        DataBuilder(
          builder: (context, services) {
            final pending = services.repo
                .conflicts(workspaceId: services.activeWorkspaceId)
                .length;
            return Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (pending > 0)
                  IconButton(
                    tooltip: 'Edits to review',
                    icon: Badge.count(
                      count: pending,
                      child: const Icon(Icons.call_split),
                    ),
                    onPressed: () => Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (_) => const ConflictsScreen(),
                      ),
                    ),
                  ),
                PopupMenuButton<String>(
                  tooltip: 'Switch workspace',
                  icon: const Icon(Icons.workspaces_outline),
                  onSelected: (value) async {
                    if (value == '__new') {
                      final controller = TextEditingController();
                      final name = await showDialog<String>(
                        context: context,
                        builder: (context) => AlertDialog(
                          title: const Text('New shared workspace'),
                          content: TextField(
                            controller: controller,
                            autofocus: true,
                            decoration: const InputDecoration(
                              labelText: 'Name',
                            ),
                          ),
                          actions: [
                            TextButton(
                              onPressed: () => Navigator.of(context).pop(),
                              child: const Text('Cancel'),
                            ),
                            FilledButton(
                              onPressed: () =>
                                  Navigator.of(context).pop(controller.text),
                              child: const Text('Create'),
                            ),
                          ],
                        ),
                      );
                      if (name != null && name.trim().isNotEmpty) {
                        services.createSharedWorkspace(name);
                      }
                    } else {
                      services.setActiveWorkspace(value);
                    }
                  },
                  itemBuilder: (_) => [
                    for (final w in services.workspaces())
                      CheckedPopupMenuItem(
                        value: w.id,
                        checked: w.id == services.activeWorkspaceId,
                        child: Text(w.name),
                      ),
                    const PopupMenuDivider(),
                    const PopupMenuItem(
                      value: '__new',
                      child: Text('New shared workspace…'),
                    ),
                  ],
                ),
              ],
            );
          },
        ),
        ListenableBuilder(
          listenable: scope.controller,
          builder: (context, _) => scope.controller.hasPassphrase
              ? IconButton(
                  tooltip: 'Lock now',
                  icon: const Icon(Icons.lock_outline),
                  onPressed: scope.controller.lockNow,
                )
              : const SizedBox.shrink(),
        ),
        if (!wide)
          IconButton(
            tooltip: 'Settings',
            icon: Icon(
              _index == _settings ? Icons.settings : Icons.settings_outlined,
            ),
            onPressed: () => setState(() => _index = _settings),
          ),
      ],
    );

    final fab = _index == _capture || _index == _devices || _index == _settings
        ? null
        : FloatingActionButton(
            tooltip: 'Quick capture',
            onPressed: _openQuickCapture,
            child: const Icon(Icons.add),
          );

    if (wide) {
      return Scaffold(
        appBar: appBar,
        floatingActionButton: fab,
        body: Row(
          children: [
            NavigationRail(
              selectedIndex: _index,
              labelType: NavigationRailLabelType.all,
              onDestinationSelected: (value) => setState(() => _index = value),
              destinations: [
                for (final d in _destinations)
                  NavigationRailDestination(
                    icon: Icon(d.$2),
                    selectedIcon: Icon(d.$3),
                    label: Text(d.$1),
                  ),
              ],
            ),
            const VerticalDivider(width: 1),
            Expanded(
              child: Align(
                alignment: Alignment.topCenter,
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 900),
                  child: _body(),
                ),
              ),
            ),
          ],
        ),
      );
    }

    return Scaffold(
      appBar: appBar,
      floatingActionButton: fab,
      body: _body(),
      bottomNavigationBar: NavigationBar(
        selectedIndex: _index == _settings ? 0 : _index,
        indicatorColor: _index == _settings ? Colors.transparent : null,
        onDestinationSelected: (value) => setState(() => _index = value),
        destinations: [
          for (final d in _destinations.take(_settings))
            NavigationDestination(
              icon: Icon(d.$2),
              selectedIcon: Icon(d.$3),
              label: d.$1,
            ),
        ],
      ),
    );
  }
}

import 'package:flutter/material.dart';

import '../app_controller.dart';
import '../app_services.dart';

/// Gives screens access to the unlocked services without a state-management
/// package. Rebuilds dependents only when the services instance changes;
/// screens listen to `services` / `services.repo.revision` for data changes.
class AppScope extends InheritedWidget {
  const AppScope({
    super.key,
    required this.controller,
    required this.services,
    required super.child,
  });

  final AppController controller;
  final AppServices services;

  static AppScope of(BuildContext context) {
    final scope = context.dependOnInheritedWidgetOfExactType<AppScope>();
    assert(scope != null, 'AppScope is missing above this widget.');
    return scope!;
  }

  @override
  bool updateShouldNotify(AppScope old) =>
      old.services != services || old.controller != controller;
}

/// Rebuilds when workspace selection or any stored content changes.
class DataBuilder extends StatelessWidget {
  const DataBuilder({super.key, required this.builder});
  final Widget Function(BuildContext context, AppServices services) builder;

  @override
  Widget build(BuildContext context) {
    final services = AppScope.of(context).services;
    return ListenableBuilder(
      listenable: Listenable.merge([services, services.repo.revision]),
      builder: (context, _) => builder(context, services),
    );
  }
}

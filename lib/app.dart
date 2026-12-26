import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'app_controller.dart';
import 'features/home/home_shell.dart';
import 'features/lock/lock_screen.dart';
import 'widgets/app_scope.dart';
import 'brand.dart';

class WorkdayContinuityApp extends StatefulWidget {
  const WorkdayContinuityApp({super.key, this.controller});

  /// Injectable for tests; production creates its own.
  final AppController? controller;

  @override
  State<WorkdayContinuityApp> createState() => _WorkdayContinuityAppState();
}

class _WorkdayContinuityAppState extends State<WorkdayContinuityApp> {
  late final AppController _controller = widget.controller ?? AppController();

  bool _onKey(KeyEvent event) {
    _controller.touch(); // Typing counts as activity for auto-lock.
    return false;
  }

  @override
  void initState() {
    super.initState();
    HardwareKeyboard.instance.addHandler(_onKey);
    _controller.start();
  }

  @override
  void dispose() {
    HardwareKeyboard.instance.removeHandler(_onKey);
    _controller.dispose();
    super.dispose();
  }

  static ThemeData _theme(Brightness brightness, Color seed) => ThemeData(
    colorScheme: ColorScheme.fromSeed(seedColor: seed, brightness: brightness),
    useMaterial3: true,
    inputDecorationTheme: const InputDecorationTheme(isDense: true),
  );

  /// Screens shown without the Navigator (locked, starting, failed) still need
  /// an Overlay for text selection menus and tooltips.
  Widget _standalone(Widget child) =>
      Overlay(initialEntries: [OverlayEntry(builder: (_) => child)]);

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: _controller,
    builder: (context, _) => MaterialApp(
      title: kAppName,
      debugShowCheckedModeBanner: false,
      themeMode: _controller.themeMode,
      theme: _theme(Brightness.light, const Color(0xFF5367A5)),
      darkTheme: _theme(Brightness.dark, const Color(0xFF879BE0)),
      // The Navigator (and with it every screen and its state) only exists
      // while the vault is unlocked. Locking removes it entirely.
      home: const HomeShell(),
      builder: (context, navigator) {
        final services = _controller.services;
        switch (_controller.phase) {
          case AppPhase.starting:
            return _standalone(
              const Scaffold(body: Center(child: CircularProgressIndicator())),
            );
          case AppPhase.failed:
            return _standalone(
              _FailureScreen(message: _controller.failure ?? 'Unknown error.'),
            );
          case AppPhase.locked:
            return _standalone(LockScreen(controller: _controller));
          case AppPhase.ready:
            if (services == null || navigator == null) {
              return _standalone(
                const Scaffold(
                  body: Center(child: CircularProgressIndicator()),
                ),
              );
            }
            return AppScope(
              controller: _controller,
              services: services,
              child: Stack(
                children: [
                  Listener(
                    behavior: HitTestBehavior.translucent,
                    onPointerDown: (_) => _controller.touch(),
                    onPointerMove: (_) => _controller.touch(),
                    onPointerSignal: (_) => _controller.touch(),
                    child: navigator,
                  ),
                  if (_controller.obscured)
                    Positioned.fill(
                      child: ColoredBox(
                        color: Theme.of(context).colorScheme.surface,
                        child: const Center(
                          child: Icon(Icons.lock_outline, size: 64),
                        ),
                      ),
                    ),
                ],
              ),
            );
        }
      },
    ),
  );
}

class _FailureScreen extends StatelessWidget {
  const _FailureScreen({required this.message});
  final String message;

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('Secure startup failed')),
    body: Padding(
      padding: const EdgeInsets.all(24),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Icon(Icons.lock_outline, size: 40),
          const SizedBox(height: 16),
          const Text(
            'The encrypted database could not be opened safely. The app '
            'stopped rather than fall back to unencrypted storage. Your data '
            'has not been changed.',
          ),
          const SizedBox(height: 12),
          SelectableText(message),
        ],
      ),
    ),
  );
}

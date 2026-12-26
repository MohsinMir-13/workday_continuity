import 'dart:async';

import 'package:flutter/material.dart';

import '../../app_controller.dart';
import '../../brand.dart';

/// Shown while a master passphrase protects the vault. No data is loaded and
/// the database is closed until unlocking succeeds.
class LockScreen extends StatefulWidget {
  const LockScreen({super.key, required this.controller});
  final AppController controller;

  @override
  State<LockScreen> createState() => _LockScreenState();
}

class _LockScreenState extends State<LockScreen> {
  final _passphrase = TextEditingController();
  final _recovery = TextEditingController();
  final _newPassphrase = TextEditingController();
  String? _error;
  bool _busy = false;
  bool _useRecovery = false;

  @override
  void initState() {
    super.initState();
    // Offer the biometric prompt once when the screen appears. It never repeats by itself.
    if (widget.controller.quickUnlockEnabled) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) unawaited(_biometric());
      });
    }
  }

  Future<void> _biometric() async {
    if (_busy) return;
    setState(() => _busy = true);
    final error = await widget.controller.unlockWithBiometrics();
    if (!mounted) return;
    setState(() {
      _busy = false;
      _error = (error == null || error.isEmpty) ? null : error;
    });
  }

  @override
  void dispose() {
    _passphrase.dispose();
    _recovery.dispose();
    _newPassphrase.dispose();
    super.dispose();
  }

  Future<void> _unlock() async {
    if (_busy || _passphrase.text.isEmpty) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    final error = await widget.controller.unlockWithPassphrase(
      _passphrase.text,
    );
    if (!mounted) return;
    setState(() {
      _busy = false;
      _error = error;
      if (error != null) _passphrase.clear();
    });
  }

  Future<void> _reset() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    final error = await widget.controller.resetWithRecoveryKey(
      _recovery.text,
      _newPassphrase.text,
    );
    if (!mounted) return;
    setState(() {
      _busy = false;
      _error = error;
    });
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    body: Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 420),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.lock_outline, size: 56),
              const SizedBox(height: 16),
              Text(kAppName, style: Theme.of(context).textTheme.headlineSmall),
              const SizedBox(height: 4),
              const Text('Your data is encrypted on this device.'),
              const SizedBox(height: 24),
              if (!_useRecovery) ...[
                TextField(
                  controller: _passphrase,
                  obscureText: true,
                  autofocus: true,
                  enableSuggestions: false,
                  autocorrect: false,
                  decoration: const InputDecoration(
                    labelText: 'Master passphrase',
                    border: OutlineInputBorder(),
                  ),
                  onSubmitted: (_) => _unlock(),
                ),
                const SizedBox(height: 12),
                SizedBox(
                  width: double.infinity,
                  child: FilledButton(
                    onPressed: _busy ? null : _unlock,
                    child: _busy
                        ? const SizedBox(
                            width: 20,
                            height: 20,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Text('Unlock'),
                  ),
                ),
                if (widget.controller.quickUnlockEnabled)
                  TextButton.icon(
                    onPressed: _busy ? null : _biometric,
                    icon: const Icon(Icons.fingerprint),
                    label: const Text('Unlock with biometrics'),
                  ),
                TextButton(
                  onPressed: () => setState(() {
                    _useRecovery = true;
                    _error = null;
                  }),
                  child: const Text('Forgot passphrase? Use recovery key'),
                ),
              ] else ...[
                TextField(
                  controller: _recovery,
                  autocorrect: false,
                  enableSuggestions: false,
                  decoration: const InputDecoration(
                    labelText: 'Recovery key',
                    helperText: '52 characters, e.g. ABCD-EFGH-…',
                    border: OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: _newPassphrase,
                  obscureText: true,
                  autocorrect: false,
                  enableSuggestions: false,
                  decoration: const InputDecoration(
                    labelText: 'New master passphrase (10+ characters)',
                    border: OutlineInputBorder(),
                  ),
                  onSubmitted: (_) => _reset(),
                ),
                const SizedBox(height: 12),
                SizedBox(
                  width: double.infinity,
                  child: FilledButton(
                    onPressed: _busy ? null : _reset,
                    child: const Text('Reset passphrase and unlock'),
                  ),
                ),
                TextButton(
                  onPressed: () => setState(() {
                    _useRecovery = false;
                    _error = null;
                  }),
                  child: const Text('Back'),
                ),
              ],
              if (_error != null) ...[
                const SizedBox(height: 8),
                Text(
                  _error!,
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                  textAlign: TextAlign.center,
                ),
              ],
            ],
          ),
        ),
      ),
    ),
  );
}

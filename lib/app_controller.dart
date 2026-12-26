import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import 'app_services.dart';
import 'security/biometric_gate.dart';
import 'security/key_vault.dart';
import 'security/quick_unlock.dart';
import 'voice/speech_service.dart';

enum AppPhase { starting, locked, ready, failed }

/// Owns the unlock state of the whole app.
///
/// With no master passphrase the app opens straight away (the keys live in
/// Keychain/Keystore) and never locks. With a passphrase set, the app starts
/// locked and locks again after the chosen idle time or after being in the
/// background; locking closes the database and wipes in-memory key material.
class AppController extends ChangeNotifier with WidgetsBindingObserver {
  AppController({
    KeyVault? vault,
    SecretStore? preferences,
    BiometricGate? gate,
  }) : vault = vault ?? KeyVault(),
       _prefs = preferences ?? FlutterSecretStore() {
    quick = QuickUnlock(vault: this.vault, gate: gate ?? LocalAuthGate());
  }

  late final QuickUnlock quick;
  bool quickUnlockEnabled = false;

  final KeyVault vault;
  final SecretStore _prefs;

  static const _themeKey = 'wcc.pref.theme';
  static const _lockKey = 'wcc.pref.autolock-seconds';
  static const _speechKey = 'wcc.pref.online-speech';

  /// Dictation engine shared by all screens. On-device only unless the user opts in.
  final DeviceSpeechService speech = DeviceSpeechService();

  AppPhase phase = AppPhase.starting;
  AppServices? services;
  String? failure;
  ThemeMode themeMode = ThemeMode.system;

  /// Idle time before locking. Null means "only when leaving the app".
  Duration? autoLockAfter = const Duration(minutes: 1);
  bool hasPassphrase = false;
  bool allowOnlineSpeech = false;

  /// True on phones/tablets while the app is not in the foreground, so the
  /// task switcher does not show private content.
  bool obscured = false;

  DateTime _lastActivity = DateTime.now();
  DateTime? _backgroundedAt;
  Timer? _idleTimer;
  int _failedUnlocks = 0;
  DateTime? _lockedOutUntil;
  bool _busy = false;

  bool get _isMobile => !kIsWeb && (Platform.isAndroid || Platform.isIOS);

  Future<void> start() async {
    WidgetsBinding.instance.addObserver(this);
    await _loadPreferences();
    hasPassphrase = await vault.hasPassphrase();
    quickUnlockEnabled = hasPassphrase && await vault.hasQuickUnlock();
    if (hasPassphrase) {
      phase = AppPhase.locked;
      notifyListeners();
    } else {
      await _openServices();
    }
  }

  Future<void> _loadPreferences() async {
    try {
      themeMode = switch (await _prefs.read(_themeKey)) {
        'light' => ThemeMode.light,
        'dark' => ThemeMode.dark,
        _ => ThemeMode.system,
      };
      final seconds = int.tryParse(await _prefs.read(_lockKey) ?? '');
      if (seconds != null) {
        autoLockAfter = seconds <= 0 ? null : Duration(seconds: seconds);
      }
      allowOnlineSpeech = (await _prefs.read(_speechKey)) == '1';
      speech.allowOnlineRecognition = allowOnlineSpeech;
    } catch (_) {
      // Preferences are cosmetic; fall back to defaults.
    }
  }

  Future<void> _openServices() async {
    if (_busy) return;
    _busy = true;
    try {
      services = await AppServices.open(vault);
      failure = null;
      phase = AppPhase.ready;
      _lastActivity = DateTime.now();
      _startIdleTimer();
    } catch (error) {
      // Never fall back to plaintext storage or a temporary key.
      services = null;
      failure = error.toString();
      phase = AppPhase.failed;
    } finally {
      _busy = false;
      notifyListeners();
    }
  }

  // ---- unlocking -----------------------------------------------------------

  /// Returns an error message, or null when unlocked.
  Future<String?> unlockWithPassphrase(String passphrase) =>
      _unlock(() => vault.unlockWithPassphrase(passphrase));

  /// Biometric quick unlock. Returns null on success. An empty string means the
  /// prompt was cancelled or failed: the screen stays on the passphrase field.
  Future<String?> unlockWithBiometrics() async {
    final until = _lockedOutUntil;
    if (until != null && DateTime.now().isBefore(until)) return '';
    try {
      if (!await quick.unlock()) return '';
    } on WrongSecretException {
      quickUnlockEnabled = false;
      notifyListeners();
      return 'Quick unlock is out of date. Use your passphrase.';
    } catch (error) {
      return error.toString();
    }
    await _openServices();
    return null;
  }

  Future<void> refreshSecurityState() async {
    hasPassphrase = await vault.hasPassphrase();
    quickUnlockEnabled = hasPassphrase && await vault.hasQuickUnlock();
    notifyListeners();
  }

  Future<void> setQuickUnlock(bool on) async {
    if (on) {
      if (!await quick.enable()) return;
    } else {
      await quick.disable();
    }
    quickUnlockEnabled = await vault.hasQuickUnlock();
    notifyListeners();
  }

  Future<String?> unlockWithRecoveryKey(String recoveryKey) =>
      _unlock(() => vault.unlockWithRecoveryKey(recoveryKey));

  Future<String?> _unlock(Future<void> Function() attempt) async {
    final until = _lockedOutUntil;
    if (until != null && DateTime.now().isBefore(until)) {
      final seconds = until.difference(DateTime.now()).inSeconds + 1;
      return 'Too many attempts. Try again in $seconds s.';
    }
    try {
      await attempt();
    } on WrongSecretException {
      _failedUnlocks++;
      if (_failedUnlocks >= 5) {
        final delay = min(300, 15 * pow(2, _failedUnlocks - 5).toInt());
        _lockedOutUntil = DateTime.now().add(Duration(seconds: delay));
      }
      return 'Incorrect passphrase or recovery key.';
    } on FormatException catch (error) {
      return error.message;
    } catch (error) {
      return error.toString();
    }
    _failedUnlocks = 0;
    _lockedOutUntil = null;
    await _openServices();
    return null;
  }

  Future<void> lockNow() async {
    if (!hasPassphrase || phase != AppPhase.ready) return;
    _idleTimer?.cancel();
    final current = services;
    services = null;
    phase = AppPhase.locked;
    notifyListeners(); // Remove all content from the widget tree first.
    await current?.shutdown();
    vault.lock();
  }

  // ---- security settings (called from the settings screen) ----------------

  Future<void> enablePassphrase(String passphrase) async {
    await vault.enablePassphrase(passphrase);
    hasPassphrase = true;
    _lastActivity = DateTime.now();
    _startIdleTimer();
    notifyListeners();
  }

  Future<void> changePassphrase(String current, String next) =>
      vault.changePassphrase(current, next);

  Future<void> disablePassphrase(String current) async {
    await vault.disablePassphrase(current);
    hasPassphrase = false;
    _idleTimer?.cancel();
    notifyListeners();
  }

  /// Forgotten passphrase: the recovery key opens the vault and sets a new one.
  Future<String?> resetWithRecoveryKey(
    String recoveryKey,
    String newPassphrase,
  ) async {
    try {
      await vault.resetPassphraseWithRecoveryKey(
        recoveryKey,
        newPassphrase: newPassphrase,
      );
    } on WrongSecretException {
      return 'Incorrect recovery key.';
    } on FormatException catch (error) {
      return error.message;
    } on ArgumentError catch (error) {
      return error.message?.toString();
    } catch (error) {
      return error.toString();
    }
    await _openServices();
    return null;
  }

  Future<void> setThemeMode(ThemeMode mode) async {
    themeMode = mode;
    notifyListeners();
    await _prefs.write(_themeKey, switch (mode) {
      ThemeMode.light => 'light',
      ThemeMode.dark => 'dark',
      ThemeMode.system => 'system',
    });
  }

  Future<void> setAutoLock(Duration? duration) async {
    autoLockAfter = duration;
    notifyListeners();
    await _prefs.write(_lockKey, '${duration?.inSeconds ?? 0}');
  }

  Future<void> setAllowOnlineSpeech(bool value) async {
    allowOnlineSpeech = value;
    speech.allowOnlineRecognition = value;
    notifyListeners();
    await _prefs.write(_speechKey, value ? '1' : '0');
  }

  /// Name shown to other devices. Reopens services so the identity picks it up.
  Future<void> renameDevice(String name) async {
    final current = services;
    if (current == null) return;
    final clean = name.trim();
    if (clean.isEmpty || clean.length > 64) return;
    current.database.putSetting('device_name', clean);
    services = null;
    phase = AppPhase.starting;
    notifyListeners();
    await current.shutdown();
    await _openServices();
  }

  // ---- activity tracking -----------------------------------------------------

  /// Call on any user interaction.
  void touch() => _lastActivity = DateTime.now();

  void _startIdleTimer() {
    _idleTimer?.cancel();
    if (!hasPassphrase) return;
    _idleTimer = Timer.periodic(const Duration(seconds: 10), (_) {
      final limit = autoLockAfter;
      if (limit != null && DateTime.now().difference(_lastActivity) >= limit) {
        unawaited(lockNow());
      }
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (_isMobile) {
      final hide = state != AppLifecycleState.resumed;
      if (hide != obscured) {
        obscured = hide;
        notifyListeners();
      }
    }
    if (!hasPassphrase) return;
    switch (state) {
      case AppLifecycleState.paused:
      case AppLifecycleState.hidden:
        _backgroundedAt ??= DateTime.now();
        if (autoLockAfter == null) unawaited(lockNow());
      case AppLifecycleState.resumed:
        final since = _backgroundedAt;
        _backgroundedAt = null;
        final limit = autoLockAfter;
        if (since != null &&
            limit != null &&
            DateTime.now().difference(since) >= limit) {
          unawaited(lockNow());
        }
      case AppLifecycleState.inactive:
      case AppLifecycleState.detached:
        break;
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _idleTimer?.cancel();
    unawaited(services?.shutdown());
    super.dispose();
  }
}

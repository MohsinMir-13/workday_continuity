import 'biometric_gate.dart';
import 'key_vault.dart';
import '../brand.dart';

/// Biometric quick unlock on top of the passphrase vault. See the scope note in
/// key_vault.dart: it is a convenience gate, not an additional cryptographic factor.
class QuickUnlock {
  QuickUnlock({required this.vault, required this.gate});

  final KeyVault vault;
  final BiometricGate gate;

  /// Whether the toggle should be offered at all.
  Future<bool> canOffer() async =>
      await vault.hasPassphrase() && await gate.isAvailable();

  Future<bool> isEnabled() => vault.hasQuickUnlock();

  /// Call while unlocked. Asks for a biometric check first, so a stolen unlocked
  /// session cannot silently switch it on.
  Future<bool> enable() async {
    if (!await gate.authenticate('Confirm to turn on quick unlock'))
      return false;
    await vault.enableQuickUnlock();
    return true;
  }

  Future<void> disable() => vault.disableQuickUnlock();

  /// Returns true when the vault is now unlocked. False means the biometric check
  /// failed or was cancelled; the caller falls back to the passphrase.
  Future<bool> unlock() async {
    if (!await vault.hasQuickUnlock()) return false;
    if (!await gate.authenticate('Unlock $kAppName')) return false;
    await vault.unlockWithQuickToken();
    return true;
  }
}

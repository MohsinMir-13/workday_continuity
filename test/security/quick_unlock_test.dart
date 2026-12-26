import 'package:flutter_test/flutter_test.dart';
import 'package:workday_continuity/security/biometric_gate.dart';
import 'package:workday_continuity/security/key_vault.dart';
import 'package:workday_continuity/security/quick_unlock.dart';

class FakeGate implements BiometricGate {
  bool available = true;
  bool accept = true;
  int prompts = 0;
  @override
  Future<bool> isAvailable() async => available;
  @override
  Future<bool> authenticate(String reason) async {
    prompts++;
    return accept;
  }
}

void main() {
  late MemorySecretStore store;
  late KeyVault vault;
  late FakeGate gate;
  late QuickUnlock quick;
  const pass = 'correct horse battery';

  setUp(() async {
    store = MemorySecretStore();
    vault = KeyVault(store: store);
    gate = FakeGate();
    quick = QuickUnlock(vault: vault, gate: gate);
  });

  test(
    'quick unlock is only offered with a passphrase and a biometric sensor',
    () async {
      expect(await quick.canOffer(), isFalse);
      await vault.enablePassphrase(pass);
      expect(await quick.canOffer(), isTrue);
      gate.available = false;
      expect(await quick.canOffer(), isFalse);
    },
  );

  test('enable, lock, then biometrics reopen the same secrets', () async {
    await vault.enablePassphrase(pass);
    final key = await vault.databaseKeyHex();
    expect(await quick.enable(), isTrue);
    vault.lock();
    await expectLater(
      vault.databaseKeyHex(),
      throwsA(isA<VaultLockedException>()),
    );
    expect(await quick.unlock(), isTrue);
    expect(await vault.databaseKeyHex(), key);
  });

  test(
    'a refused biometric check leaves the vault locked and nothing is read',
    () async {
      await vault.enablePassphrase(pass);
      await quick.enable();
      vault.lock();
      gate.accept = false;
      expect(await quick.unlock(), isFalse);
      await expectLater(
        vault.databaseKeyHex(),
        throwsA(isA<VaultLockedException>()),
      );
    },
  );

  test('turning on needs a biometric confirmation', () async {
    await vault.enablePassphrase(pass);
    gate.accept = false;
    expect(await quick.enable(), isFalse);
    expect(await vault.hasQuickUnlock(), isFalse);
  });

  test('removing the passphrase removes quick unlock', () async {
    await vault.enablePassphrase(pass);
    await quick.enable();
    await vault.disablePassphrase(pass);
    expect(await vault.hasQuickUnlock(), isFalse);
  });

  test('the passphrase still works after quick unlock was used', () async {
    await vault.enablePassphrase(pass);
    await quick.enable();
    vault.lock();
    await vault.unlockWithPassphrase(pass);
    expect(await vault.databaseKeyHex(), hasLength(64));
  });
}

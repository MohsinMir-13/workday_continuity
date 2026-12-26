import 'package:flutter_test/flutter_test.dart';
import 'package:workday_continuity/security/key_vault.dart';

KeyVault _vault(MemorySecretStore store) =>
    KeyVault(store: store)..kdfOverride = KdfParams.test;

void main() {
  const passphrase = 'correct horse battery';

  group('VaultCrypto', () {
    test(
      'passphrase wrap round trips and rejects a wrong passphrase',
      () async {
        final secret = List<int>.generate(64, (i) => i);
        final wrapped = await VaultCrypto.wrapWithPassphrase(
          passphrase,
          secret,
          params: KdfParams.test,
        );
        expect(
          await VaultCrypto.unwrapWithPassphrase(passphrase, wrapped),
          secret,
        );
        await expectLater(
          VaultCrypto.unwrapWithPassphrase('wrong passphrase!', wrapped),
          throwsA(isA<WrongSecretException>()),
        );
      },
    );

    test('wrapping is randomised and tampering is detected', () async {
      final secret = List<int>.filled(32, 7);
      final a = await VaultCrypto.wrapWithPassphrase(
        passphrase,
        secret,
        params: KdfParams.test,
      );
      final b = await VaultCrypto.wrapWithPassphrase(
        passphrase,
        secret,
        params: KdfParams.test,
      );
      expect(a, isNot(b));
      final flipped =
          a.substring(0, a.length - 4) + (a.endsWith('AAAA') ? 'BBBB' : 'AAAA');
      await expectLater(
        VaultCrypto.unwrapWithPassphrase(passphrase, flipped),
        throwsA(anything),
      );
    });

    test('recovery key wrap round trips', () async {
      final key = RecoveryKey.generate();
      final secret = List<int>.generate(48, (i) => 255 - i);
      final wrapped = await VaultCrypto.wrapWithRecoveryKey(key, secret);
      expect(await VaultCrypto.unwrapWithRecoveryKey(key, wrapped), secret);
      await expectLater(
        VaultCrypto.unwrapWithRecoveryKey(RecoveryKey.generate(), wrapped),
        throwsA(isA<WrongSecretException>()),
      );
    });
  });

  group('RecoveryKey', () {
    test(
      'format and parse round trip, tolerating case, spaces and look-alikes',
      () {
        final key = RecoveryKey.generate();
        final text = RecoveryKey.format(key);
        expect(text.replaceAll('-', '').length, 52);
        expect(text.split('-'), hasLength(13));
        expect(RecoveryKey.parse(text), key);
        expect(RecoveryKey.parse(text.toLowerCase().replaceAll('-', ' ')), key);
      },
    );

    test('wrong length and bad characters are rejected', () {
      expect(() => RecoveryKey.parse('ABCD-EFGH'), throwsFormatException);
      expect(() => RecoveryKey.parse('U' * 52), throwsFormatException);
    });
  });

  group('KeyVault', () {
    test('creates stable random keys without a passphrase', () async {
      final store = MemorySecretStore();
      final first = await _vault(store).databaseKeyHex();
      expect(first, matches(RegExp(r'^[0-9a-f]{64}$')));
      expect(await _vault(store).databaseKeyHex(), first);
      expect(await _vault(MemorySecretStore()).databaseKeyHex(), isNot(first));
    });

    test(
      'a passphrase removes the plaintext key from the store and locks the vault',
      () async {
        final store = MemorySecretStore();
        final vault = _vault(store);
        final key = await vault.databaseKeyHex();
        final seed = await vault.identitySeed();
        await vault.enablePassphrase(passphrase);
        expect(await vault.hasPassphrase(), isTrue);

        final stored = store.values.values.join('\n');
        expect(
          stored.contains(key),
          isFalse,
          reason: 'DB key must not remain readable',
        );
        expect(
          stored.contains(
            seed.map((b) => b.toRadixString(16).padLeft(2, '0')).join(),
          ),
          isFalse,
        );

        vault.lock();
        await expectLater(
          vault.databaseKeyHex(),
          throwsA(isA<VaultLockedException>()),
        );

        final reopened = _vault(store);
        await expectLater(
          reopened.unlockWithPassphrase('not the passphrase'),
          throwsA(isA<WrongSecretException>()),
        );
        await reopened.unlockWithPassphrase(passphrase);
        expect(await reopened.databaseKeyHex(), key);
        expect(await reopened.identitySeed(), seed);
      },
    );

    test('short passphrases are refused and nothing changes', () async {
      final store = MemorySecretStore();
      final vault = _vault(store);
      final key = await vault.databaseKeyHex();
      await expectLater(vault.enablePassphrase('short'), throwsArgumentError);
      expect(await vault.hasPassphrase(), isFalse);
      expect(await _vault(store).databaseKeyHex(), key);
    });

    test('change and disable passphrase', () async {
      final store = MemorySecretStore();
      final vault = _vault(store);
      final key = await vault.databaseKeyHex();
      await vault.enablePassphrase(passphrase);
      await vault.changePassphrase(passphrase, 'a brand new passphrase');
      vault.lock();
      await expectLater(
        _vault(store).unlockWithPassphrase(passphrase),
        throwsA(isA<WrongSecretException>()),
      );
      final again = _vault(store);
      await again.unlockWithPassphrase('a brand new passphrase');
      expect(await again.databaseKeyHex(), key);
      await again.disablePassphrase('a brand new passphrase');
      expect(await again.hasPassphrase(), isFalse);
      expect(await _vault(store).databaseKeyHex(), key);
    });

    test(
      'the recovery key unlocks after the passphrase is forgotten',
      () async {
        final store = MemorySecretStore();
        final vault = _vault(store);
        final key = await vault.databaseKeyHex();
        await vault.enablePassphrase(passphrase);
        final recovery = await vault.createRecoveryKey();
        vault.lock();

        final other = _vault(store);
        await other.unlockWithRecoveryKey(recovery);
        expect(await other.databaseKeyHex(), key);

        final reset = _vault(store);
        await reset.resetPassphraseWithRecoveryKey(
          recovery,
          newPassphrase: 'fresh passphrase 123',
        );
        reset.lock();
        final check = _vault(store);
        await check.unlockWithPassphrase('fresh passphrase 123');
        expect(await check.databaseKeyHex(), key);
      },
    );

    test('a wrong recovery key is rejected', () async {
      final store = MemorySecretStore();
      final vault = _vault(store);
      await vault.databaseKeyHex();
      await vault.enablePassphrase(passphrase);
      await vault.createRecoveryKey();
      vault.lock();
      await expectLater(
        _vault(
          store,
        ).unlockWithRecoveryKey(RecoveryKey.format(RecoveryKey.generate())),
        throwsA(isA<WrongSecretException>()),
      );
    });
  });
}

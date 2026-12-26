import 'dart:convert';
import 'dart:isolate';
import 'dart:math';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

/// Minimal key-provider contract used by the encrypted database. Production
/// uses [KeyVault]; tests can inject deterministic keys without platform APIs.
abstract interface class DatabaseKeyProvider {
  Future<String> databaseKeyHex();
}

/// Platform key/value store backed by Android Keystore or Apple Keychain.
/// A key provider that can survive a crash in the middle of a database key rotation.
abstract interface class RotatingKeyProvider implements DatabaseKeyProvider {
  /// The key a rotation was about to switch to, or null when none is pending.
  Future<String?> pendingDatabaseKeyHex();

  /// The database was found encrypted with the pending key: make it permanent.
  Future<void> commitDatabaseKeyRotation();
}

abstract interface class SecretStore {
  Future<String?> read(String key);
  Future<void> write(String key, String value);
  Future<void> delete(String key);
}

class FlutterSecretStore implements SecretStore {
  FlutterSecretStore({FlutterSecureStorage? storage})
    : _storage =
          storage ??
          const FlutterSecureStorage(
            aOptions: AndroidOptions(
              resetOnError: false,
              migrateOnAlgorithmChange: true,
              migrateWithBackup: true,
              storageNamespace: 'workday_continuity_secure_v1',
            ),
            iOptions: IOSOptions(
              accessibility: KeychainAccessibility.unlocked_this_device,
              synchronizable: false,
            ),
            mOptions: MacOsOptions(
              accessibility: KeychainAccessibility.unlocked,
              synchronizable: false,
              usesDataProtectionKeychain: false,
            ),
          );
  final FlutterSecureStorage _storage;

  @override
  Future<String?> read(String key) => _storage.read(key: key);
  @override
  Future<void> write(String key, String value) =>
      _storage.write(key: key, value: value);
  @override
  Future<void> delete(String key) => _storage.delete(key: key);
}

/// In-memory store for unit tests only.
class MemorySecretStore implements SecretStore {
  final Map<String, String> values = {};
  @override
  Future<String?> read(String key) async => values[key];
  @override
  Future<void> write(String key, String value) async => values[key] = value;
  @override
  Future<void> delete(String key) async => values.remove(key);
}

class VaultLockedException implements Exception {
  const VaultLockedException();
  @override
  String toString() =>
      'The vault is locked. Unlock it with the master passphrase.';
}

class WrongSecretException implements Exception {
  const WrongSecretException([
    this.message = 'Incorrect passphrase or recovery key.',
  ]);
  final String message;
  @override
  String toString() => message;
}

/// Argon2id cost parameters, stored with every wrapped secret so they can be
/// raised later without breaking existing vaults.
class KdfParams {
  const KdfParams({
    this.memoryKiB = 19456,
    this.iterations = 2,
    this.parallelism = 1,
  });
  final int memoryKiB;
  final int iterations;
  final int parallelism;

  /// OWASP minimum for Argon2id. Raise on fast devices; the values are stored
  /// in each wrapped blob.
  static const standard = KdfParams();

  /// Cheap parameters for unit tests only.
  static const test = KdfParams(memoryKiB: 64, iterations: 1, parallelism: 1);
}

/// Pure wrapping helpers (no platform APIs) so they can be unit tested.
class VaultCrypto {
  static const _aad = 'workday-continuity/vault-wrap/v1';

  static Future<String> wrapWithPassphrase(
    String passphrase,
    List<int> plaintext, {
    KdfParams params = KdfParams.standard,
  }) async {
    final salt = _randomBytes(16);
    final key = await _passphraseKey(passphrase, salt, params);
    return _seal(key, plaintext, {
      'kdf': 'argon2id',
      'm': params.memoryKiB,
      't': params.iterations,
      'p': params.parallelism,
      'salt': base64Encode(salt),
    });
  }

  static Future<List<int>> unwrapWithPassphrase(
    String passphrase,
    String wrapped,
  ) async {
    final envelope = _parse(wrapped);
    if (envelope['kdf'] != 'argon2id') {
      throw const FormatException('Unsupported key-derivation function.');
    }
    final params = KdfParams(
      memoryKiB: _boundedInt(envelope['m'], 8, 1 << 18),
      iterations: _boundedInt(envelope['t'], 1, 20),
      parallelism: _boundedInt(envelope['p'], 1, 16),
    );
    final salt = base64Decode(envelope['salt'] as String);
    final key = await _passphraseKey(passphrase, salt, params);
    return _open(key, envelope);
  }

  /// Wraps with a random 256-bit recovery key (no stretching needed).
  static Future<String> wrapWithRecoveryKey(
    List<int> recoveryKey,
    List<int> plaintext,
  ) async {
    final key = await _recoveryKey(recoveryKey);
    return _seal(key, plaintext, {'kdf': 'recovery-hkdf'});
  }

  static Future<List<int>> unwrapWithRecoveryKey(
    List<int> recoveryKey,
    String wrapped,
  ) async {
    final envelope = _parse(wrapped);
    if (envelope['kdf'] != 'recovery-hkdf') {
      throw const FormatException('Unsupported recovery wrap.');
    }
    return _open(await _recoveryKey(recoveryKey), envelope);
  }

  static Future<SecretKey> _passphraseKey(
    String passphrase,
    List<int> salt,
    KdfParams params,
  ) {
    final argon = Argon2id(
      parallelism: params.parallelism,
      memory: params.memoryKiB,
      iterations: params.iterations,
      hashLength: 32,
    );
    return argon.deriveKeyFromPassword(password: passphrase, nonce: salt);
  }

  static Future<SecretKey> _recoveryKey(List<int> recoveryKey) {
    if (recoveryKey.length != 32) {
      throw const FormatException('Recovery key must be 256 bits.');
    }
    return Hkdf(hmac: Hmac.sha256(), outputLength: 32).deriveKey(
      secretKey: SecretKey(recoveryKey),
      nonce: utf8.encode('workday-continuity/recovery/v1'),
      info: utf8.encode('vault-wrap'),
    );
  }

  static Future<String> _seal(
    SecretKey key,
    List<int> plaintext,
    Map<String, Object?> header,
  ) async {
    final box = await AesGcm.with256bits().encrypt(
      plaintext,
      secretKey: key,
      nonce: _randomBytes(12),
      aad: utf8.encode(_aad),
    );
    return jsonEncode({
      'v': 1,
      ...header,
      'nonce': base64Encode(box.nonce),
      'ct': base64Encode(box.cipherText),
      'mac': base64Encode(box.mac.bytes),
    });
  }

  static Future<List<int>> _open(
    SecretKey key,
    Map<String, Object?> envelope,
  ) async {
    try {
      return await AesGcm.with256bits().decrypt(
        SecretBox(
          base64Decode(envelope['ct'] as String),
          nonce: base64Decode(envelope['nonce'] as String),
          mac: Mac(base64Decode(envelope['mac'] as String)),
        ),
        secretKey: key,
        aad: utf8.encode(_aad),
      );
    } on SecretBoxAuthenticationError {
      throw const WrongSecretException();
    }
  }

  static Map<String, Object?> _parse(String wrapped) {
    final decoded = jsonDecode(wrapped);
    if (decoded is! Map || decoded['v'] != 1) {
      throw const FormatException('Unsupported wrapped secret.');
    }
    return Map<String, Object?>.from(decoded);
  }

  static int _boundedInt(Object? value, int min, int max) {
    if (value is! int || value < min || value > max) {
      throw const FormatException('Key-derivation parameter out of range.');
    }
    return value;
  }
}

/// 256-bit recovery key shown to the user once, as 13 groups of 4 Crockford
/// base32 characters.
class RecoveryKey {
  static const _alphabet = '0123456789ABCDEFGHJKMNPQRSTVWXYZ';

  static List<int> generate() => _randomBytes(32);

  static String format(List<int> bytes) {
    if (bytes.length != 32)
      throw ArgumentError('Recovery key must be 32 bytes.');
    final buffer = StringBuffer();
    var bits = 0;
    var value = 0;
    for (final byte in bytes) {
      value = (value << 8) | byte;
      bits += 8;
      while (bits >= 5) {
        buffer.write(_alphabet[(value >> (bits - 5)) & 31]);
        bits -= 5;
      }
      value &= (1 << bits) - 1;
    }
    if (bits > 0) buffer.write(_alphabet[(value << (5 - bits)) & 31]);
    final text = buffer.toString();
    return [
      for (var i = 0; i < text.length; i += 4)
        text.substring(i, min(i + 4, text.length)),
    ].join('-');
  }

  /// Accepts any case and ignores dashes/spaces; maps I/L→1 and O→0.
  static List<int> parse(String input) {
    final cleaned = input
        .toUpperCase()
        .replaceAll(RegExp(r'[\s\-]'), '')
        .replaceAll('I', '1')
        .replaceAll('L', '1')
        .replaceAll('O', '0');
    if (cleaned.length != 52) {
      throw const FormatException('A recovery key has 52 characters.');
    }
    final bytes = <int>[];
    var bits = 0;
    var value = 0;
    for (final char in cleaned.split('')) {
      final index = _alphabet.indexOf(char);
      if (index < 0)
        throw const FormatException('Invalid recovery-key character.');
      value = (value << 5) | index;
      bits += 5;
      if (bits >= 8) {
        bytes.add((value >> (bits - 8)) & 255);
        bits -= 8;
        value &= (1 << bits) - 1;
      }
    }
    if (bytes.length != 32 || value != 0) {
      throw const FormatException('Recovery key is malformed.');
    }
    return bytes;
  }
}

class _VaultSecrets {
  _VaultSecrets(this.databaseKey, this.identitySeed);
  final List<int> databaseKey;
  final List<int> identitySeed;

  factory _VaultSecrets.decode(List<int> bytes) {
    final json = jsonDecode(utf8.decode(bytes));
    if (json is! Map)
      throw const FormatException('Vault payload is malformed.');
    final db = _hexDecode(json['db'] as String);
    final seed = _hexDecode(json['seed'] as String);
    if (db.length != 32 || seed.length != 32) {
      throw const FormatException('Vault key sizes are invalid.');
    }
    return _VaultSecrets(db, seed);
  }

  List<int> encode() => utf8.encode(
    jsonEncode({
      'db': _hexEncode(databaseKey),
      'seed': _hexEncode(identitySeed),
    }),
  );

  void wipe() {
    for (var i = 0; i < databaseKey.length; i++) {
      databaseKey[i] = 0;
    }
    for (var i = 0; i < identitySeed.length; i++) {
      identitySeed[i] = 0;
    }
  }
}

/// Holds the two long-lived secrets of this installation: the SQLCipher
/// database key and the Ed25519 device-identity seed.
///
/// Without a master passphrase they sit in Keychain/Keystore and the app
/// opens automatically. With a passphrase they are removed from the platform
/// store and kept only as an Argon2id-wrapped blob, so the app cannot open
/// (and no identity can sign) until the passphrase or recovery key is given.
class KeyVault implements RotatingKeyProvider {
  KeyVault({SecretStore? store}) : _store = store ?? FlutterSecretStore();

  final SecretStore _store;
  _VaultSecrets? _cache;

  static const _dbKeyName = 'wcc.sqlcipher.database-key.v2';
  static const _identitySeedName = 'wcc.device-signing-seed.v1';
  static const _passphraseWrapName = 'wcc.vault.passphrase-wrap.v1';
  static const _recoveryWrapName = 'wcc.vault.recovery-wrap.v1';
  static const _legacyDeviceIdName = 'wcc.device-id.v1';
  static const _rotationName = 'wcc.vault.rotation-pending.v1';
  static const _quickTokenName = 'wcc.vault.quick-token.v1';
  static const _quickWrapName = 'wcc.vault.quick-wrap.v1';

  /// Test hook to use cheap Argon2 parameters.
  KdfParams kdfOverride = KdfParams.standard;
  KdfParams get _activeKdf => kdfOverride;

  // Argon2id is deliberately slow; run it off the UI isolate.
  Future<List<int>> _unwrapPassphrase(String passphrase, String wrapped) async {
    try {
      return await Isolate.run(
        () => VaultCrypto.unwrapWithPassphrase(passphrase, wrapped),
      );
    } on RemoteError catch (error) {
      if (error.toString().contains('WrongSecretException')) {
        throw const WrongSecretException();
      }
      rethrow;
    }
  }

  Future<String> _wrapPassphrase(
    String passphrase,
    List<int> plaintext, {
    required KdfParams params,
  }) => Isolate.run(
    () => VaultCrypto.wrapWithPassphrase(passphrase, plaintext, params: params),
  );

  bool get isUnlocked => _cache != null;

  Future<bool> hasPassphrase() async =>
      (await _store.read(_passphraseWrapName)) != null;

  Future<bool> hasRecoveryKey() async =>
      (await _store.read(_recoveryWrapName)) != null;

  @override
  Future<String> databaseKeyHex() async =>
      _hexEncode((await _secrets()).databaseKey);

  /// Ed25519 seed. Losing it intentionally means losing this device identity;
  /// it is never silently regenerated while a wrapped copy exists.
  Future<List<int>> identitySeed() async =>
      List<int>.of((await _secrets()).identitySeed);

  Future<_VaultSecrets> _secrets() async {
    final cached = _cache;
    if (cached != null) return cached;
    if (await hasPassphrase()) throw const VaultLockedException();

    var db = await _store.read(_dbKeyName);
    var seed = await _store.read(_identitySeedName);
    if (db == null) {
      db = _hexEncode(_randomBytes(32));
      await _store.write(_dbKeyName, db);
    }
    if (seed == null) {
      seed = _hexEncode(_randomBytes(32));
      await _store.write(_identitySeedName, seed);
    }
    final secrets = _VaultSecrets(_hexDecode(db), _hexDecode(seed));
    if (secrets.databaseKey.length != 32 || secrets.identitySeed.length != 32) {
      throw StateError(
        'Stored key material has an invalid format. Refusing to continue.',
      );
    }
    return _cache = secrets;
  }

  // ---- passphrase --------------------------------------------------------

  static const int minPassphraseLength = 10;

  void _checkPassphrase(String passphrase) {
    if (passphrase.length < minPassphraseLength) {
      throw ArgumentError(
        'Use at least $minPassphraseLength characters (a few random words work well).',
      );
    }
  }

  Future<void> unlockWithPassphrase(String passphrase) async {
    final wrapped = await _store.read(_passphraseWrapName);
    if (wrapped == null) {
      await _secrets();
      return;
    }
    final bytes = await _unwrapPassphrase(passphrase, wrapped);
    _cache = _VaultSecrets.decode(bytes);
  }

  Future<void> unlockWithRecoveryKey(String recoveryKey) async {
    final wrapped = await _store.read(_recoveryWrapName);
    if (wrapped == null) throw StateError('No recovery key has been created.');
    final bytes = await VaultCrypto.unwrapWithRecoveryKey(
      RecoveryKey.parse(recoveryKey),
      wrapped,
    );
    _cache = _VaultSecrets.decode(bytes);
  }

  /// Protects the vault with a master passphrase. The platform-store copies
  /// of the keys are deleted only after the wrapped copy has been verified.
  Future<void> enablePassphrase(String passphrase) async {
    _checkPassphrase(passphrase);
    if (await hasPassphrase()) {
      throw StateError('A passphrase is already set; change it instead.');
    }
    final secrets = await _secrets();
    final wrapped = await _wrapPassphrase(
      passphrase,
      secrets.encode(),
      params: _activeKdf,
    );
    final check = _VaultSecrets.decode(
      await _unwrapPassphrase(passphrase, wrapped),
    );
    if (!_sameBytes(check.databaseKey, secrets.databaseKey) ||
        !_sameBytes(check.identitySeed, secrets.identitySeed)) {
      throw StateError(
        'Passphrase wrap verification failed; nothing was changed.',
      );
    }
    await _store.write(_passphraseWrapName, wrapped);
    await _store.delete(_dbKeyName);
    await _store.delete(_identitySeedName);
  }

  Future<void> changePassphrase(String current, String next) async {
    _checkPassphrase(next);
    final wrapped = await _store.read(_passphraseWrapName);
    if (wrapped == null) throw StateError('No passphrase is set.');
    final bytes = await _unwrapPassphrase(current, wrapped);
    final rewrapped = await _wrapPassphrase(next, bytes, params: _activeKdf);
    await _unwrapPassphrase(next, rewrapped);
    await _store.write(_passphraseWrapName, rewrapped);
    _cache ??= _VaultSecrets.decode(bytes);
  }

  Future<void> disablePassphrase(String current) async {
    final wrapped = await _store.read(_passphraseWrapName);
    if (wrapped == null) return;
    final secrets = _VaultSecrets.decode(
      await _unwrapPassphrase(current, wrapped),
    );
    await _store.write(_dbKeyName, _hexEncode(secrets.databaseKey));
    await _store.write(_identitySeedName, _hexEncode(secrets.identitySeed));
    await _store.delete(_passphraseWrapName);
    await disableQuickUnlock();
    _cache = secrets;
  }

  // ---- recovery key -------------------------------------------------------

  /// Creates (or replaces) the recovery key and returns it for display. It is
  /// shown exactly once and never stored in readable form.
  Future<String> createRecoveryKey() async {
    final secrets = await _secrets();
    final key = RecoveryKey.generate();
    final wrapped = await VaultCrypto.wrapWithRecoveryKey(
      key,
      secrets.encode(),
    );
    await _store.write(_recoveryWrapName, wrapped);
    final display = RecoveryKey.format(key);
    for (var i = 0; i < key.length; i++) {
      key[i] = 0;
    }
    return display;
  }

  /// Forgotten-passphrase path: unlock with the recovery key, then set a new
  /// passphrase (or remove the passphrase when [newPassphrase] is null).
  Future<void> resetPassphraseWithRecoveryKey(
    String recoveryKey, {
    String? newPassphrase,
  }) async {
    await unlockWithRecoveryKey(recoveryKey);
    final secrets = _cache!;
    if (newPassphrase == null) {
      await _store.write(_dbKeyName, _hexEncode(secrets.databaseKey));
      await _store.write(_identitySeedName, _hexEncode(secrets.identitySeed));
      await _store.delete(_passphraseWrapName);
      return;
    }
    _checkPassphrase(newPassphrase);
    final wrapped = await _wrapPassphrase(
      newPassphrase,
      secrets.encode(),
      params: _activeKdf,
    );
    await _store.write(_passphraseWrapName, wrapped);
    await _store.delete(_dbKeyName);
    await _store.delete(_identitySeedName);
  }

  // ---- biometric quick unlock ----------------------------------------------
  //
  // Honest scope: this is a convenience, not a second cryptographic factor. A
  // random token in the platform secure store unwraps a copy of the vault
  // secrets; the app asks the OS for a biometric check before reading it. Anyone
  // who can read the secure store while the device is unlocked, or who defeats
  // the OS biometric check, can open the vault. The passphrase and recovery key
  // always keep working, and turning the feature off deletes both items.

  Future<bool> hasQuickUnlock() async =>
      (await _store.read(_quickWrapName)) != null &&
      (await _store.read(_quickTokenName)) != null;

  /// Needs the vault to be unlocked (the passphrase was just entered).
  Future<void> enableQuickUnlock() async {
    if (!await hasPassphrase()) {
      throw StateError(
        'Quick unlock only applies when a master passphrase is set.',
      );
    }
    final secrets = _cache;
    if (secrets == null) throw const VaultLockedException();
    final token = _randomBytes(32);
    final wrapped = await VaultCrypto.wrapWithRecoveryKey(
      token,
      secrets.encode(),
    );
    await _store.write(_quickWrapName, wrapped);
    await _store.write(_quickTokenName, _hexEncode(token));
    for (var i = 0; i < token.length; i++) {
      token[i] = 0;
    }
  }

  /// The caller must have passed the biometric check first.
  Future<void> unlockWithQuickToken() async {
    final wrapped = await _store.read(_quickWrapName);
    final tokenHex = await _store.read(_quickTokenName);
    if (wrapped == null || tokenHex == null) {
      throw StateError('Quick unlock is not set up.');
    }
    final token = _hexDecode(tokenHex);
    try {
      _cache = _VaultSecrets.decode(
        await VaultCrypto.unwrapWithRecoveryKey(token, wrapped),
      );
    } on WrongSecretException {
      await disableQuickUnlock(); // stale after a key change: fall back to the passphrase
      rethrow;
    }
  }

  Future<void> disableQuickUnlock() async {
    await _store.delete(_quickWrapName);
    await _store.delete(_quickTokenName);
  }

  // ---- database key rotation -------------------------------------------------
  //
  // Crash-safe in three steps. begin() stores the new key (sealed under the
  // current one) plus the already-wrapped replacement for the passphrase blob,
  // so nothing needs the passphrase again. The database is then re-keyed in
  // place. commit() swaps the stored secrets. If the app dies between re-keying
  // and commit, the next open fails with the current key, tries the pending
  // one, and commits.

  @override
  Future<String?> pendingDatabaseKeyHex() async {
    final raw = await _store.read(_rotationName);
    if (raw == null) return null;
    final secrets = _cache ?? await _secrets();
    final json = jsonDecode(raw) as Map<String, Object?>;
    final key = await VaultCrypto.unwrapWithRecoveryKey(
      secrets.databaseKey,
      json['newKey'] as String,
    );
    return _hexEncode(key);
  }

  /// Returns the new database key as hex. The caller re-keys the database and then calls
  /// [commitDatabaseKeyRotation]. With a master passphrase set, [passphrase] is required.
  Future<String> beginDatabaseKeyRotation({String? passphrase}) async {
    final secrets = await _secrets();
    final hasPass = await hasPassphrase();
    if (hasPass && (passphrase == null || passphrase.isEmpty)) {
      throw ArgumentError(
        'Enter your master passphrase to rotate the database key.',
      );
    }
    final newKey = _randomBytes(32);
    final replacement = _VaultSecrets(
      newKey,
      List<int>.of(secrets.identitySeed),
    );
    final record = <String, Object?>{
      'newKey': await VaultCrypto.wrapWithRecoveryKey(
        secrets.databaseKey,
        newKey,
      ),
    };
    if (hasPass) {
      final current = await _store.read(_passphraseWrapName);
      await _unwrapPassphrase(
        passphrase!,
        current!,
      ); // proves the passphrase before anything changes
      record['passphraseWrap'] = await _wrapPassphrase(
        passphrase,
        replacement.encode(),
        params: _activeKdf,
      );
    }
    await _store.write(_rotationName, jsonEncode(record));
    return _hexEncode(newKey);
  }

  /// Makes the pending key permanent (used by crash recovery in the database layer).
  @override
  Future<void> commitDatabaseKeyRotation() async {
    await _commitRotation();
  }

  Future<bool> _commitRotation() async {
    final raw = await _store.read(_rotationName);
    if (raw == null) return false;
    final json = jsonDecode(raw) as Map<String, Object?>;
    final secrets = _cache ?? await _secrets();
    final newKey = await VaultCrypto.unwrapWithRecoveryKey(
      secrets.databaseKey,
      json['newKey'] as String,
    );
    final replacement = _VaultSecrets(
      newKey,
      List<int>.of(secrets.identitySeed),
    );
    final passphraseWrap = json['passphraseWrap'];
    if (passphraseWrap is String) {
      await _store.write(_passphraseWrapName, passphraseWrap);
    } else {
      await _store.write(_dbKeyName, _hexEncode(newKey));
    }
    final hadRecovery = (await _store.read(_recoveryWrapName)) != null;
    await _store.delete(_recoveryWrapName); // wrapped the old key
    await disableQuickUnlock(); // wrapped the old key
    await _store.delete(_rotationName);
    secrets.wipe();
    _cache = replacement;
    return hadRecovery;
  }

  /// Makes the pending key permanent and reports whether an existing recovery key
  /// was invalidated by it (the caller should then create a new one).
  Future<bool> finishDatabaseKeyRotation() => _commitRotation();

  /// Wipes the in-memory copies. Best effort only: Dart strings handed out by
  /// [databaseKeyHex] cannot be zeroed.
  void lock() {
    _cache?.wipe();
    _cache = null;
  }

  /// Legacy compatibility with the first source scaffold.
  @Deprecated('Use the public-key-derived device identity.')
  Future<String> legacyDeviceId() async {
    var value = await _store.read(_legacyDeviceIdName);
    if (value == null) {
      value = _hexEncode(_randomBytes(16));
      await _store.write(_legacyDeviceIdName, value);
    }
    return value;
  }
}

List<int> _randomBytes(int count) {
  final random = Random.secure();
  return List<int>.generate(count, (_) => random.nextInt(256));
}

String _hexEncode(List<int> bytes) =>
    bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

List<int> _hexDecode(String value) {
  if (value.length.isOdd || !RegExp(r'^[0-9a-fA-F]*$').hasMatch(value)) {
    throw StateError(
      'Stored key material has an invalid format. Refusing to continue.',
    );
  }
  return [
    for (var i = 0; i < value.length; i += 2)
      int.parse(value.substring(i, i + 2), radix: 16),
  ];
}

bool _sameBytes(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  var difference = 0;
  for (var i = 0; i < a.length; i++) {
    difference |= a[i] ^ b[i];
  }
  return difference == 0;
}

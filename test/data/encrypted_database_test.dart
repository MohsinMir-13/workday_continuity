import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:workday_continuity/data/encrypted_database.dart';
import 'package:workday_continuity/security/key_vault.dart';
import 'package:sqlite3/sqlite3.dart';

class FixedDatabaseKey implements DatabaseKeyProvider {
  FixedDatabaseKey(this.value);
  final String value;

  @override
  Future<String> databaseKeyHex() async => value;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'SQLCipher database persists data and rejects a different key',
    () async {
      final directory = await Directory.systemTemp.createTemp('wcc-sqlcipher-');
      final databasePath = '${directory.path}/local.db';
      const goodKey =
          '00112233445566778899aabbccddeeff'
          '102132435465768798a9bacbdcedfe0f';
      const wrongKey =
          'ffeeddccbbaa99887766554433221100'
          '0fdecdbc9a8978675645342510211000';

      try {
        final first = EncryptedDatabase(
          FixedDatabaseKey(goodKey),
          databasePath: databasePath,
          applyAppleBackupExclusion: false,
        );
        await first.open();
        first.saveProfile(id: 'profile-1', name: 'Local profile');
        expect(first.profiles(), hasLength(1));
        await first.close();

        final reopened = EncryptedDatabase(
          FixedDatabaseKey(goodKey),
          databasePath: databasePath,
          applyAppleBackupExclusion: false,
        );
        await reopened.open();
        expect(reopened.profiles().single['display_name'], 'Local profile');
        await reopened.close();

        final wrong = EncryptedDatabase(
          FixedDatabaseKey(wrongKey),
          databasePath: databasePath,
          applyAppleBackupExclusion: false,
        );
        await expectLater(wrong.open(), throwsA(anything));

        // A regular SQLite connection without the SQLCipher key must not be
        // able to read the application schema.
        final unkeyed = sqlite3.open(databasePath);
        try {
          expect(
            () => unkeyed.select('SELECT * FROM profiles'),
            throwsA(anything),
          );
        } finally {
          unkeyed.close();
        }
      } finally {
        await directory.delete(recursive: true);
      }
    },
  );
}

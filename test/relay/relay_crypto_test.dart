import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' as hash;
import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:workday_continuity/relay/relay_crypto.dart';

void main() {
  final vectors =
      jsonDecode(File('relay_server/vectors/relay_v1.json').readAsStringSync())
          as Map<String, dynamic>;
  final workspace = vectors['workspace'] as Map<String, dynamic>;
  final keys = WorkspaceKeys(
    workspaceId: workspace['id'] as String,
    indexKey: hexDecode(workspace['indexKeyHex'] as String),
    epochs: {
      for (final e
          in (workspace['epochKeysHex'] as Map<String, dynamic>).entries)
        int.parse(e.key): hexDecode(e.value as String),
    },
  );

  test(
    'device id and request signature match the TypeScript reference',
    () async {
      final device = vectors['device'] as Map<String, dynamic>;
      final pair = await Ed25519().newKeyPairFromSeed(
        hexDecode(device['seedHex'] as String),
      );
      final pub = (await pair.extractPublicKey()).bytes;
      expect(hexEncode(pub), device['publicKeyHex']);
      expect(
        hash.sha256.convert(pub).toString().substring(0, 32),
        device['deviceId'],
      );

      final req = vectors['request'] as Map<String, dynamic>;
      final body = utf8.encode(req['bodyUtf8'] as String);
      expect(hash.sha256.convert(body).toString(), req['bodySha256Hex']);
      final canonical =
          'WCR1\n${req['method']}\n${req['target']}\n${req['time']}\n${req['nonce']}\n${hash.sha256.convert(body)}';
      expect(canonical, req['canonicalUtf8']);
      final signature = await Ed25519().sign(
        utf8.encode(canonical),
        keyPair: pair,
      );
      expect(hexEncode(signature.bytes), req['signatureHex']);
    },
  );

  test('pseudonymised ids match', () async {
    expect(
      await keys.itemKey(workspace['itemId'] as String),
      workspace['itemKey'],
    );
    expect(await keys.blobId('attachment-9'), workspace['blobId']);
  });

  test('envelopes seal to the same bytes and open again', () async {
    final itemKey = workspace['itemKey'] as String;
    for (final v in vectors['envelopes'] as List) {
      final e = v as Map<String, dynamic>;
      final sealed = await keys.sealItem(
        e['epoch'] as int,
        itemKey,
        utf8.encode(e['plaintextUtf8'] as String),
        nonce: hexDecode(e['nonceHex'] as String),
      );
      expect(hexEncode(sealed), e['envelopeHex']);
      final (epoch, plain) = await keys.openItem(
        hexDecode(e['envelopeHex'] as String),
        itemKey,
      );
      expect(epoch, e['epoch']);
      expect(utf8.decode(plain), e['plaintextUtf8']);
    }
  });

  test('blob parts match', () async {
    final v = (vectors['blobParts'] as List).single as Map<String, dynamic>;
    final blobId = workspace['blobId'] as String;
    final sealed = await keys.sealBlobPart(
      v['epoch'] as int,
      blobId,
      v['part'] as int,
      v['total'] as int,
      utf8.encode(v['plaintextUtf8'] as String),
      nonce: hexDecode(v['nonceHex'] as String),
    );
    expect(hexEncode(sealed), v['partHex']);
    final opened = await keys.openBlobPart(
      sealed,
      blobId,
      v['part'] as int,
      v['total'] as int,
    );
    expect(utf8.decode(opened), v['plaintextUtf8']);
  });

  test('tampering and relocation are detected', () async {
    final itemKey = await keys.itemKey('doc');
    final sealed = await keys.sealItem(0, itemKey, utf8.encode('payload'));
    final flipped = List<int>.of(sealed)..[sealed.length - 20] ^= 1;
    await expectLater(
      keys.openItem(flipped, itemKey),
      throwsA(isA<RelayCryptoException>()),
    );
    await expectLater(
      keys.openItem(sealed, await keys.itemKey('other')),
      throwsA(isA<RelayCryptoException>()),
    );
    final elsewhere = WorkspaceKeys(
      workspaceId: 'ws-other',
      indexKey: keys.indexKey,
      epochs: {0: hexDecode(workspace['epochKeysHex']['0'] as String)},
    );
    await expectLater(
      elsewhere.openItem(sealed, itemKey),
      throwsA(isA<RelayCryptoException>()),
    );
    final unknownEpoch = List<int>.of(sealed)..[4] = 9;
    await expectLater(
      keys.openItem(unknownEpoch, itemKey),
      throwsA(isA<RelayCryptoException>()),
    );
  });

  test('padding hides small differences in size', () async {
    final a = await keys.sealItem(0, 'k', utf8.encode('a'));
    final b = await keys.sealItem(0, 'k', utf8.encode('a' * 900));
    expect(a.length, b.length);
  });

  test('base64url decoding is strict', () {
    expect(b64uDecode('a+b/'), isNull);
    expect(b64uDecode('AB'), isNull); // non-canonical trailing bits
    expect(b64uDecode('A'), isNull);
    expect(b64uDecode(b64uEncode([1, 2, 3]), exactLength: 3), [1, 2, 3]);
  });

  test('key sets merge deterministically and rotation adds an epoch', () {
    final a = WorkspaceKeys.generate('ws');
    final b = WorkspaceKeys.generate('ws');
    expect(a.merged(b).sameAs(b.merged(a)), isTrue);
    final c = WorkspaceKeys.fromJson('ws', a.toJson());
    expect(c.sameAs(a), isTrue);
    expect(c.rotate(), 1);
    expect(c.merged(a).epochNumbers, {0, 1});
  });
}

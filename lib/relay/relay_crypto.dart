import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

/// Client-side cryptography of the optional relay (protocol WCR1). The relay
/// only ever stores what these functions produce. relay_server/vectors/
/// relay_v1.json pins every byte, and test/relay/relay_crypto_test.dart checks
/// this file against it.

const int kPadBlock = 1024;
const int kRelayPlainPart = 1024 * 1024;

String b64uEncode(List<int> bytes) =>
    base64Url.encode(bytes).replaceAll('=', '');

final RegExp _b64uChars = RegExp(r'^[A-Za-z0-9_-]*$');

/// Strict unpadded base64url: returns null for anything non-canonical.
Uint8List? b64uDecode(
  Object? value, {
  int? exactLength,
  int maxLength = 4000000,
}) {
  if (value is! String ||
      value.length > maxLength ||
      !_b64uChars.hasMatch(value)) {
    return null;
  }
  if (value.length % 4 == 1) return null;
  try {
    final bytes = base64Url.decode(base64Url.normalize(value));
    if (b64uEncode(bytes) != value) return null;
    if (exactLength != null && bytes.length != exactLength) return null;
    return Uint8List.fromList(bytes);
  } on FormatException {
    return null;
  }
}

String hexEncode(List<int> bytes) =>
    bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

Uint8List hexDecode(String hex) {
  if (hex.length.isOdd || !RegExp(r'^[0-9a-fA-F]*$').hasMatch(hex)) {
    throw const FormatException('hex');
  }
  return Uint8List.fromList([
    for (var i = 0; i < hex.length; i += 2)
      int.parse(hex.substring(i, i + 2), radix: 16),
  ]);
}

class RelayCryptoException implements Exception {
  const RelayCryptoException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// What the members of one workspace share and the relay must never see.
class WorkspaceKeys {
  WorkspaceKeys({
    required this.workspaceId,
    required List<int> indexKey,
    required Map<int, List<int>> epochs,
  }) : indexKey = Uint8List.fromList(indexKey),
       _epochs = {
         for (final e in epochs.entries) e.key: Uint8List.fromList(e.value),
       } {
    if (this.indexKey.length != 32 ||
        _epochs.isEmpty ||
        _epochs.values.any((k) => k.length != 32)) {
      throw const RelayCryptoException('Invalid workspace key set.');
    }
  }

  factory WorkspaceKeys.generate(String workspaceId, {Random? random}) {
    final r = random ?? Random.secure();
    List<int> bytes() => List<int>.generate(32, (_) => r.nextInt(256));
    return WorkspaceKeys(
      workspaceId: workspaceId,
      indexKey: bytes(),
      epochs: {0: bytes()},
    );
  }

  final String workspaceId;

  /// Constant key that pseudonymises item and attachment ids on the relay.
  final Uint8List indexKey;
  final Map<int, Uint8List> _epochs;

  /// The same epoch keys with another index key, to work out the pseudonyms
  /// an earlier index key produced.
  WorkspaceKeys withIndexKey(List<int> otherIndexKey) => WorkspaceKeys(
    workspaceId: workspaceId,
    indexKey: otherIndexKey,
    epochs: _epochs,
  );

  Set<int> get epochNumbers => _epochs.keys.toSet();
  int get currentEpoch => _epochs.keys.reduce(max);
  bool hasEpoch(int epoch) => _epochs.containsKey(epoch);

  /// Adds a fresh key (used when a device is revoked) and returns its epoch.
  int rotate({Random? random}) {
    final r = random ?? Random.secure();
    final next = currentEpoch + 1;
    _epochs[next] = Uint8List.fromList(
      List<int>.generate(32, (_) => r.nextInt(256)),
    );
    return next;
  }

  Future<String> _tag(String label, String id) async {
    final mac = await Hmac.sha256().calculateMac(
      utf8.encode('$label|$id'),
      secretKey: SecretKey(indexKey),
    );
    return b64uEncode(mac.bytes);
  }

  Future<String> itemKey(String itemId) => _tag('item', itemId);
  Future<String> blobId(String attachmentId) => _tag('att', attachmentId);

  SecretKey _key(int epoch) {
    final key = _epochs[epoch];
    if (key == null)
      throw RelayCryptoException('Missing key for epoch $epoch.');
    return SecretKey(key);
  }

  static final AesGcm _aes = AesGcm.with256bits();

  static List<int> _randomNonce() {
    final r = Random.secure();
    return List<int>.generate(12, (_) => r.nextInt(256));
  }

  Future<Uint8List> _seal({
    required int type,
    required int epoch,
    required List<int> plain,
    required String aad,
    List<int>? nonce,
  }) async {
    final n = nonce ?? _randomNonce();
    final box = await _aes.encrypt(
      plain,
      secretKey: _key(epoch),
      nonce: n,
      aad: utf8.encode(aad),
    );
    final header = ByteData(5)
      ..setUint8(0, type)
      ..setUint32(1, epoch, Endian.big);
    return Uint8List.fromList([
      ...header.buffer.asUint8List(),
      ...n,
      ...box.cipherText,
      ...box.mac.bytes,
    ]);
  }

  Future<(int, Uint8List)> _open({
    required int type,
    required List<int> blob,
    required String Function(int epoch) aad,
  }) async {
    if (blob.length < 5 + 12 + 16 || blob[0] != type) {
      throw const RelayCryptoException('Malformed relay data.');
    }
    final epoch = ByteData.sublistView(
      Uint8List.fromList(blob.sublist(1, 5)),
    ).getUint32(0, Endian.big);
    final box = SecretBox(
      blob.sublist(17, blob.length - 16),
      nonce: blob.sublist(5, 17),
      mac: Mac(blob.sublist(blob.length - 16)),
    );
    try {
      final plain = await _aes.decrypt(
        box,
        secretKey: _key(epoch),
        aad: utf8.encode(aad(epoch)),
      );
      return (epoch, Uint8List.fromList(plain));
    } on SecretBoxAuthenticationError {
      throw const RelayCryptoException('Relay data failed authentication.');
    }
  }

  /// `1 | epoch u32be | nonce(12) | AES-256-GCM(len u32be | data | zeros to 1 KiB) | tag`
  Future<Uint8List> sealItem(
    int epoch,
    String itemKey,
    List<int> plaintext, {
    List<int>? nonce,
  }) {
    final padded = Uint8List(
      ((4 + plaintext.length + kPadBlock - 1) ~/ kPadBlock) * kPadBlock,
    );
    ByteData.sublistView(padded).setUint32(0, plaintext.length, Endian.big);
    padded.setRange(4, 4 + plaintext.length, plaintext);
    return _seal(
      type: 1,
      epoch: epoch,
      plain: padded,
      aad: 'WCR1-ENV|$workspaceId|$epoch|$itemKey',
      nonce: nonce,
    );
  }

  Future<(int, Uint8List)> openItem(List<int> blob, String itemKey) async {
    final (epoch, padded) = await _open(
      type: 1,
      blob: blob,
      aad: (e) => 'WCR1-ENV|$workspaceId|$e|$itemKey',
    );
    if (padded.length < 4)
      throw const RelayCryptoException('Malformed relay data.');
    final length = ByteData.sublistView(padded).getUint32(0, Endian.big);
    if (length > padded.length - 4)
      throw const RelayCryptoException('Malformed relay data.');
    return (epoch, Uint8List.sublistView(padded, 4, 4 + length));
  }

  /// `2 | epoch u32be | nonce(12) | AES-256-GCM(part) | tag`, bound to its place in the attachment.
  Future<Uint8List> sealBlobPart(
    int epoch,
    String blobId,
    int part,
    int total,
    List<int> data, {
    List<int>? nonce,
  }) => _seal(
    type: 2,
    epoch: epoch,
    plain: data,
    aad: 'WCR1-BLOB|$workspaceId|$blobId|$epoch|$part|$total',
    nonce: nonce,
  );

  Future<Uint8List> openBlobPart(
    List<int> blob,
    String blobId,
    int part,
    int total,
  ) async {
    final (_, plain) = await _open(
      type: 2,
      blob: blob,
      aad: (e) => 'WCR1-BLOB|$workspaceId|$blobId|$e|$part|$total',
    );
    return plain;
  }

  Map<String, Object?> toJson() => {
    'indexKey': b64uEncode(indexKey),
    'epochs': {
      for (final e in _epochs.entries) '${e.key}': b64uEncode(e.value),
    },
  };

  factory WorkspaceKeys.fromJson(String workspaceId, Object? json) {
    if (json is! Map)
      throw const RelayCryptoException('Invalid workspace key set.');
    final index = b64uDecode(json['indexKey'], exactLength: 32);
    final raw = json['epochs'];
    if (index == null || raw is! Map || raw.isEmpty || raw.length > 10000) {
      throw const RelayCryptoException('Invalid workspace key set.');
    }
    final epochs = <int, List<int>>{};
    for (final entry in raw.entries) {
      final number =
          entry.key is String &&
              RegExp(r'^\d{1,9}$').hasMatch(entry.key as String)
          ? int.parse(entry.key as String)
          : null;
      final key = b64uDecode(entry.value, exactLength: 32);
      if (number == null || key == null)
        throw const RelayCryptoException('Invalid workspace key set.');
      epochs[number] = key;
    }
    return WorkspaceKeys(
      workspaceId: workspaceId,
      indexKey: index,
      epochs: epochs,
    );
  }

  /// Deterministic union used when two devices exchange key sets: every epoch
  /// from either side is kept; where both have an epoch (or the index key) with
  /// different bytes, the lexicographically smaller wins, so both sides converge.
  WorkspaceKeys merged(WorkspaceKeys other) {
    String hex(List<int> b) => hexEncode(b);
    final index = hex(indexKey).compareTo(hex(other.indexKey)) <= 0
        ? indexKey
        : other.indexKey;
    final epochs = <int, List<int>>{..._epochs};
    for (final e in other._epochs.entries) {
      final mine = epochs[e.key];
      if (mine == null || hex(e.value).compareTo(hex(mine)) < 0)
        epochs[e.key] = e.value;
    }
    return WorkspaceKeys(
      workspaceId: workspaceId,
      indexKey: index,
      epochs: epochs,
    );
  }

  bool sameAs(WorkspaceKeys other) {
    if (hexEncode(indexKey) != hexEncode(other.indexKey)) return false;
    if (_epochs.length != other._epochs.length) return false;
    for (final e in _epochs.entries) {
      final o = other._epochs[e.key];
      if (o == null || hexEncode(o) != hexEncode(e.value)) return false;
    }
    return true;
  }
}

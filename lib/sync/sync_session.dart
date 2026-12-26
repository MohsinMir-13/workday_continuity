import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import '../data/content_repository.dart';
import '../relay/relay_key_store.dart';
import '../domain/sync_models.dart';
import '../security/pairing_service.dart';
import 'sync_protocol.dart';
import 'sync_transport.dart';

class SyncPeer {
  const SyncPeer({required this.id, required this.name});
  final String id;
  final String name;
}

class SyncRunResult {
  const SyncRunResult({
    required this.summary,
    required this.peerDeviceId,
    required this.peerName,
    required this.workspaces,
  });
  final SyncSummary summary;
  final String peerDeviceId;
  final String peerName;
  final int workspaces;
}

/// Lets an already-trusted device connect and sync. The host side answers
/// frames from [handleFrame]; nothing is served until a signed handshake from
/// a trusted, non-revoked device succeeds.
class SyncHost {
  SyncHost({required this.handshake, required this.repo, this.relayKeys});

  final TrustedSessionHandshake handshake;
  final ContentRepository repo;
  final RelayKeyStore? relayKeys;
  void Function(String peerDeviceId, String peerName)? onPeerConnected;

  SecureSession? _session;
  SyncResponder? _responder;
  SyncTransport? _transport;

  bool get isHosting => _transport != null;

  Future<void> startLocalNetwork(
    LocalNetworkTransport transport, {
    required String serviceName,
  }) async {
    if (_transport != null) throw StateError('Sync host is already running.');
    await transport.startHost(serviceName: serviceName, onFrame: handleFrame);
    _transport = transport;
  }

  Future<void> startBluetooth(BluetoothLeTransport transport) async {
    if (_transport != null) throw StateError('Sync host is already running.');
    await transport.startHost(onFrame: handleFrame);
    _transport = transport;
  }

  Future<List<int>> handleFrame(List<int> frame) async {
    final envelope = _decode(frame);
    switch (envelope['stage']) {
      case 'trusted_hello':
        _closeSession();
        final result = await handshake.respond(_wire(envelope));
        _session = result.session;
        _responder = SyncResponder(
          repo: repo,
          peerDeviceId: result.peerDeviceId,
          relayKeys: relayKeys,
        );
        onPeerConnected?.call(result.peerDeviceId, result.peerDisplayName);
        return _encode('trusted_accept', result.wire!);
      case 'secure_message':
        final session = _session;
        final responder = _responder;
        if (session == null || responder == null) {
          throw StateError('No authenticated sync session.');
        }
        try {
          final clear = await session.decryptFrame(_wire(envelope));
          final decoded = jsonDecode(utf8.decode(clear));
          _wipe(clear);
          if (decoded is! Map)
            throw const FormatException('Request is not an object.');
          final reply = await responder.handle(
            Map<String, Object?>.from(decoded),
          );
          final replyBytes = utf8.encode(jsonEncode(reply));
          final encrypted = await session.encryptFrame(replyBytes);
          return _encode('secure_reply', encrypted);
        } catch (_) {
          _closeSession();
          rethrow;
        }
    }
    throw const FormatException('Unknown sync stage.');
  }

  void _closeSession() {
    _session?.close();
    _session = null;
    _responder = null;
  }

  Future<void> stop() async {
    final transport = _transport;
    _transport = null;
    _closeSession();
    if (transport is LocalNetworkTransport) {
      await transport.stopHost();
    } else if (transport is BluetoothLeTransport) {
      await transport.stopHost();
    }
  }
}

/// Connects to a trusted device and synchronises shared workspaces.
class SyncClient {
  SyncClient({required this.handshake, required this.repo, this.relayKeys});

  final TrustedSessionHandshake handshake;
  final ContentRepository repo;
  final RelayKeyStore? relayKeys;

  Future<List<SyncPeer>> discover(
    SyncTransport transport, {
    Duration timeout = const Duration(seconds: 8),
  }) async {
    if (transport is LocalNetworkTransport) {
      final peers = await transport.discoverPeers(timeout: timeout);
      return [
        for (final p in peers)
          SyncPeer(id: p.peerId, name: '${p.name} (${p.host})'),
      ];
    }
    if (transport is BluetoothLeTransport) {
      final peers = await transport.discoverPeers(timeout: timeout);
      return [for (final p in peers) SyncPeer(id: p.id, name: p.name)];
    }
    throw ArgumentError('Unsupported transport.');
  }

  Future<SyncRunResult> sync({
    required SyncTransport transport,
    required String peerAddress,
    required List<String> workspaceIds,
    String? expectedPeerId,
    void Function(String message)? onProgress,
  }) async {
    SecureSession? session;
    try {
      onProgress?.call('Connecting');
      await transport.connect(peerAddress);
      final hello = await handshake.createHello();
      final response = await transport.exchangeEncryptedFrames(
        _encode('trusted_hello', hello.wire),
      );
      final envelope = _decode(response);
      if (envelope['stage'] != 'trusted_accept') {
        throw const FormatException(
          'The device did not accept the secure session.',
        );
      }
      final result = await handshake.finish(
        hello,
        _wire(envelope),
        expectedPeerId: expectedPeerId,
      );
      final active = session = result.session;

      Future<Map<String, Object?>> send(Map<String, Object?> request) async {
        final encrypted = await active.encryptFrame(
          utf8.encode(jsonEncode(request)),
        );
        final wireReply = await transport.exchangeEncryptedFrames(
          _encode('secure_message', encrypted),
        );
        final replyEnvelope = _decode(wireReply);
        if (replyEnvelope['stage'] != 'secure_reply') {
          throw const FormatException('Invalid secure reply.');
        }
        final clear = await active.decryptFrame(_wire(replyEnvelope));
        final decoded = jsonDecode(utf8.decode(clear));
        _wipe(clear);
        if (decoded is! Map)
          throw const FormatException('Reply is not an object.');
        return Map<String, Object?>.from(decoded);
      }

      var total = SyncSummary.empty;
      var count = 0;
      for (final workspaceId in workspaceIds) {
        if (!repo.isMember(workspaceId, result.peerDeviceId)) continue;
        total += await SyncInitiator(
          repo: repo,
          send: send,
          peerDeviceId: result.peerDeviceId,
          onProgress: onProgress,
          relayKeys: relayKeys,
        ).run(workspaceId);
        count++;
      }
      return SyncRunResult(
        summary: total,
        peerDeviceId: result.peerDeviceId,
        peerName: result.peerDisplayName,
        workspaces: count,
      );
    } finally {
      session?.close();
      await transport.disconnect();
    }
  }
}

Uint8List _encode(String stage, String wire) => Uint8List.fromList(
  utf8.encode(jsonEncode({'v': 1, 'stage': stage, 'wire': wire})),
);

Map<String, Object?> _decode(List<int> bytes) {
  if (bytes.isEmpty || bytes.length > 2 * 1024 * 1024) {
    throw const FormatException('Sync message size is invalid.');
  }
  final decoded = jsonDecode(utf8.decode(bytes));
  if (decoded is! Map || decoded['v'] != 1 || decoded['stage'] is! String) {
    throw const FormatException('Sync message is malformed.');
  }
  return Map<String, Object?>.from(decoded);
}

String _wire(Map<String, Object?> envelope) {
  final wire = envelope['wire'];
  if (wire is! String || wire.isEmpty || wire.length > 2 * 1024 * 1024) {
    throw const FormatException('Sync payload is invalid.');
  }
  return wire;
}

void _wipe(List<int> bytes) {
  for (var i = 0; i < bytes.length; i++) {
    bytes[i] = 0;
  }
}

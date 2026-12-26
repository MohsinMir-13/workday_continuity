import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../security/pairing_service.dart';
import '../sync/sync_transport.dart';
import '../brand.dart';

class PairingTransportPeer {
  const PairingTransportPeer({
    required this.id,
    required this.name,
    this.address,
    this.rssi,
  });

  final String id;
  final String name;
  final String? address;
  final int? rssi;
}

/// Coordinates the authenticated pairing protocol over either a local TCP
/// socket discovered by Bonjour or a BLE GATT connection.
///
/// The transport is never trusted by itself. Every pairing stage is validated
/// by PairingService and every post-pairing application message is encrypted
/// with the resulting SecureSession.
class PairingTransportCoordinator {
  PairingTransportCoordinator({
    required this.pairing,
    this.onHostChallenge,
    this.onHostPaired,
    this.onSecureMessage,
  });

  final PairingService pairing;
  final void Function(PairingChallenge challenge)? onHostChallenge;
  final void Function(String deviceId, String displayName)? onHostPaired;
  final Future<List<int>> Function(List<int> cleartext)? onSecureMessage;

  SyncTransport? _hostTransport;
  SyncTransport? _clientTransport;
  PairingInvitation? _hostInvitation;
  PairingChallenge? _hostChallenge;
  Completer<String>? _hostApprovalCode;
  SecureSession? _hostSession;
  SecureSession? _guestSession;
  String? _guestInvitationId;
  final Set<SyncTransport> _usedTransports = {};
  bool _disposed = false;

  PairingInvitation? get activeInvitation => _hostInvitation;
  PairingChallenge? get pendingHostChallenge => _hostChallenge;
  bool get isHosting => _hostTransport != null;
  bool get hasGuestSession => _guestSession != null;

  Future<PairingInvitation> startHosting({
    required SyncTransport transport,
    required String workspaceId,
    String serviceName = kAppName,
    int port = 0,
    InternetAddress? bindAddress,
    bool publishBonjour = true,
  }) async {
    _checkOpen();
    if (_hostTransport != null) {
      throw StateError('A pairing host is already running.');
    }
    _usedTransports.add(transport);

    final invitation = await pairing.createInvitation(workspaceId: workspaceId);

    try {
      if (transport is LocalNetworkTransport) {
        await transport.startHost(
          serviceName: serviceName,
          port: port,
          bindAddress: bindAddress,
          publishBonjour: publishBonjour,
          onFrame: _handleHostFrame,
        );
      } else if (transport is BluetoothLeTransport) {
        await transport.startHost(onFrame: _handleHostFrame);
      } else {
        throw ArgumentError('Unsupported pairing transport type.');
      }
    } catch (_) {
      pairing.cancelHostInvitation(invitation.invitationId);
      rethrow;
    }

    _hostTransport = transport;
    _hostInvitation = invitation;
    return invitation;
  }

  Future<List<PairingTransportPeer>> discoverPeers(
    SyncTransport transport, {
    Duration timeout = const Duration(seconds: 8),
  }) async {
    _checkOpen();
    _usedTransports.add(transport);
    if (transport is LocalNetworkTransport) {
      final results = await transport.discoverPeers(timeout: timeout);
      return results
          .map(
            (peer) => PairingTransportPeer(
              id: peer.peerId,
              name: peer.name,
              address: '${peer.host}:${peer.port}',
            ),
          )
          .toList(growable: false);
    }
    if (transport is BluetoothLeTransport) {
      final results = await transport.discoverPeers(timeout: timeout);
      return results
          .map(
            (peer) => PairingTransportPeer(
              id: peer.id,
              name: peer.name,
              rssi: peer.rssi,
            ),
          )
          .toList(growable: false);
    }
    throw ArgumentError('Unsupported pairing transport type.');
  }

  Future<void> connect({
    required SyncTransport transport,
    required String peerId,
  }) async {
    _checkOpen();
    _usedTransports.add(transport);
    if (_clientTransport != null) {
      await _clientTransport!.disconnect();
    }
    await transport.connect(peerId);
    _clientTransport = transport;
  }

  Future<JoinVerification> beginJoining({
    required String invitationCode,
    String? displayName,
  }) async {
    _checkOpen();
    final transport = _clientTransport;
    if (transport == null) throw StateError('Connect to a host first.');

    final request = await pairing.createJoinRequest(
      invitationCode: invitationCode,
      displayName: displayName,
    );
    final response = await transport.exchangeEncryptedFrames(
      _encodeEnvelope('join_request', request.wireMessage),
    );
    final envelope = _decodeEnvelope(response);
    if (envelope['stage'] != 'challenge') {
      throw const FormatException(
        'Host returned an unexpected pairing response.',
      );
    }

    final verification = await pairing.verifyHostChallenge(
      invitationId: request.invitationId,
      wireMessage: _requiredWire(envelope),
    );
    _guestInvitationId = request.invitationId;
    return verification;
  }

  Future<SecureSession> confirmJoining({required String displayedCode}) async {
    _checkOpen();
    final transport = _clientTransport;
    final invitationId = _guestInvitationId;
    if (transport == null || invitationId == null) {
      throw StateError('Begin a pairing request before confirming.');
    }

    // PairingService returns the same signed guest confirmation if an earlier
    // transport response was lost. This allows the host approval response to
    // be safely retried without generating a new key schedule.
    final confirmation = await pairing.createGuestConfirmation(
      invitationId: invitationId,
      displayedCode: displayedCode,
    );
    final approvalResponse = await transport.exchangeEncryptedFrames(
      _encodeEnvelope('guest_confirmation', confirmation),
    );
    final approval = _decodeEnvelope(approvalResponse);
    if (approval['stage'] != 'host_approval') {
      throw const FormatException('Host did not return a final approval.');
    }

    final finalization = await pairing.acceptHostApproval(
      invitationId: invitationId,
      wireMessage: _requiredWire(approval),
    );
    final receiptResponse = await transport.exchangeEncryptedFrames(
      _encodeEnvelope('guest_final_receipt', finalization.wireMessage),
    );
    final receipt = _decodeEnvelope(receiptResponse);
    if (receipt['stage'] != 'paired' ||
        receipt['invitation_id'] != invitationId) {
      throw const FormatException(
        'Host did not acknowledge the final pairing receipt.',
      );
    }

    await pairing.acceptHostPairingAcknowledgement(
      invitationId: invitationId,
      wireMessage: _requiredWire(receipt),
    );

    _guestSession?.close();
    _guestSession = finalization.session;
    _guestInvitationId = null;
    return finalization.session;
  }

  /// Human action on the host: compare the six-digit value shown on both
  /// devices, then pass the host's local displayed value here.
  void approveOnHost(String displayedCode) {
    _checkOpen();
    final pending = _hostApprovalCode;
    if (_hostChallenge == null || pending == null || pending.isCompleted) {
      throw StateError('There is no pending host approval.');
    }
    if (displayedCode.trim().length != 6 ||
        !RegExp(r'^\d{6}$').hasMatch(displayedCode.trim())) {
      throw const FormatException(
        'Enter the six-digit code shown on this host.',
      );
    }
    pending.complete(displayedCode.trim());
  }

  Future<List<int>> sendSecureMessage(List<int> cleartext) async {
    _checkOpen();
    final transport = _clientTransport;
    final session = _guestSession;
    if (transport == null || session == null) {
      throw StateError('There is no established guest secure session.');
    }

    final encrypted = await session.encryptFrame(cleartext);
    try {
      final response = await transport.exchangeEncryptedFrames(
        _encodeEnvelope('secure_message', encrypted),
      );
      final envelope = _decodeEnvelope(response);
      if (envelope['stage'] != 'secure_reply') {
        throw const FormatException('Invalid secure-message response.');
      }
      return await session.decryptFrame(_requiredWire(envelope));
    } catch (_) {
      session.close();
      _guestSession = null;
      rethrow;
    }
  }

  Future<List<int>> _handleHostFrame(List<int> frame) async {
    _checkOpen();
    final envelope = _decodeEnvelope(frame);
    final stage = envelope['stage'];

    if (stage == 'join_request') {
      final challenge = await pairing.acceptJoinRequest(
        _requiredWire(envelope),
      );
      _hostChallenge = challenge;
      _hostApprovalCode = Completer<String>();
      onHostChallenge?.call(challenge);
      return _encodeEnvelope('challenge', challenge.wireMessage);
    }

    if (stage == 'guest_confirmation') {
      final challenge = _hostChallenge;
      final codeCompleter = _hostApprovalCode;
      if (challenge == null || codeCompleter == null) {
        throw StateError('No host-side join request is pending.');
      }
      final hostCode = await codeCompleter.future.timeout(
        const Duration(minutes: 2),
        onTimeout: () => throw TimeoutException('Host approval timed out.'),
      );
      final established = await pairing.approveGuest(
        invitationId: challenge.invitationId,
        guestConfirmationWire: _requiredWire(envelope),
        hostDisplayedCode: hostCode,
      );
      if (!identical(_hostSession, established.session)) {
        _hostSession?.close();
        _hostSession = established.session;
      }
      return _encodeEnvelope('host_approval', established.wireMessage);
    }

    if (stage == 'guest_final_receipt') {
      final challenge = _hostChallenge;
      if (challenge == null) {
        throw StateError('No host-side pairing approval is pending.');
      }
      final acknowledgement = await pairing.acceptGuestFinalAcknowledgement(
        invitationId: challenge.invitationId,
        wireMessage: _requiredWire(envelope),
      );
      onHostPaired?.call(
        challenge.joiningDeviceId,
        challenge.joiningDisplayName,
      );
      return Uint8List.fromList(
        utf8.encode(
          jsonEncode({
            'v': 1,
            'stage': 'paired',
            'invitation_id': challenge.invitationId,
            'wire': acknowledgement,
          }),
        ),
      );
    }

    if (stage == 'secure_message') {
      final session = _hostSession;
      final handler = onSecureMessage;
      if (session == null || handler == null) {
        throw StateError(
          'No host secure session or application message handler.',
        );
      }
      List<int>? cleartext;
      List<int>? reply;
      try {
        cleartext = await session.decryptFrame(_requiredWire(envelope));
        reply = await handler(cleartext);
        final encryptedReply = await session.encryptFrame(reply);
        return _encodeEnvelope('secure_reply', encryptedReply);
      } catch (_) {
        session.close();
        _hostSession = null;
        rethrow;
      } finally {
        if (cleartext != null) {
          for (var index = 0; index < cleartext.length; index++) {
            cleartext[index] = 0;
          }
        }
        if (reply != null) {
          for (var index = 0; index < reply.length; index++) {
            reply[index] = 0;
          }
        }
      }
    }

    throw const FormatException('Unknown pairing transport stage.');
  }

  Future<void> stopHosting() async {
    final transport = _hostTransport;
    final invitationId =
        _hostChallenge?.invitationId ?? _hostInvitation?.invitationId;
    if (invitationId != null) pairing.cancelHostInvitation(invitationId);
    _hostTransport = null;
    _hostInvitation = null;
    _hostChallenge = null;
    _hostApprovalCode = null;
    _hostSession?.close();
    _hostSession = null;
    if (transport is LocalNetworkTransport) {
      await transport.stopHost();
    } else if (transport is BluetoothLeTransport) {
      await transport.stopHost();
    }
  }

  Future<void> disconnectClient() async {
    final transport = _clientTransport;
    final invitationId = _guestInvitationId;
    if (invitationId != null) pairing.cancelGuestInvitation(invitationId);
    _clientTransport = null;
    _guestSession?.close();
    _guestSession = null;
    _guestInvitationId = null;
    if (transport != null) await transport.disconnect();
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _hostSession?.close();
    _guestSession?.close();
    _hostSession = null;
    _guestSession = null;
    _hostApprovalCode = null;
    final hostInvitationId =
        _hostChallenge?.invitationId ?? _hostInvitation?.invitationId;
    if (hostInvitationId != null) {
      pairing.cancelHostInvitation(hostInvitationId);
    }
    if (_guestInvitationId != null) {
      pairing.cancelGuestInvitation(_guestInvitationId!);
    }
    _hostChallenge = null;
    _hostInvitation = null;
    _guestInvitationId = null;
    _clientTransport = null;
    _hostTransport = null;

    for (final transport in _usedTransports) {
      if (transport is LocalNetworkTransport) {
        await transport.dispose();
      } else if (transport is BluetoothLeTransport) {
        await transport.dispose();
      } else {
        await transport.disconnect();
      }
    }
    _usedTransports.clear();
  }

  void _checkOpen() {
    if (_disposed)
      throw StateError('Pairing transport coordinator is disposed.');
  }
}

Uint8List _encodeEnvelope(String stage, String wireMessage) =>
    Uint8List.fromList(
      utf8.encode(jsonEncode({'v': 1, 'stage': stage, 'wire': wireMessage})),
    );

Map<String, Object?> _decodeEnvelope(List<int> bytes) {
  if (bytes.isEmpty || bytes.length > 2 * 1024 * 1024) {
    throw const FormatException('Pairing transport message size is invalid.');
  }
  final decoded = jsonDecode(utf8.decode(bytes));
  if (decoded is! Map) {
    throw const FormatException('Pairing transport message is not an object.');
  }
  final result = Map<String, Object?>.from(decoded);
  if (result['v'] != 1 || result['stage'] is! String) {
    throw const FormatException(
      'Pairing transport version or stage is invalid.',
    );
  }
  return result;
}

String _requiredWire(Map<String, Object?> envelope) {
  final wire = envelope['wire'];
  if (wire is! String || wire.isEmpty || wire.length > 2 * 1024 * 1024) {
    throw const FormatException('Pairing transport payload is invalid.');
  }
  return wire;
}

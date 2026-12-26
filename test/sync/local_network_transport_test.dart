import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:workday_continuity/security/pairing_service.dart';
import 'package:workday_continuity/security/pairing_transport_coordinator.dart';
import 'package:workday_continuity/sync/sync_transport.dart';

class _MemoryTrustedStore implements TrustedDeviceStore {
  final Map<String, Map<String, String>> devices = {};

  @override
  Future<void> saveTrustedDevice({
    required String deviceId,
    required String displayName,
    required String publicKeyBase64,
  }) async {
    devices[deviceId] = {
      'display_name': displayName,
      'public_key': publicKeyBase64,
    };
  }
}

void main() {
  test(
    'signed QR pairing completes over local TCP and carries encrypted messages',
    () async {
      final hostStore = _MemoryTrustedStore();
      final guestStore = _MemoryTrustedStore();
      final hostPairing = await PairingService.createForTest(
        deviceStore: hostStore,
        displayName: 'Host mac',
      );
      final guestPairing = await PairingService.createForTest(
        deviceStore: guestStore,
        displayName: 'Guest phone',
      );

      final hostTransport = LocalNetworkTransport();
      final guestTransport = LocalNetworkTransport();
      late PairingTransportCoordinator hostCoordinator;
      PairingChallenge? hostChallenge;
      var hostPaired = false;

      hostCoordinator = PairingTransportCoordinator(
        pairing: hostPairing,
        onHostChallenge: (challenge) {
          hostChallenge = challenge;
          // Test harness simulates the host operator comparing the displayed
          // code and explicitly pressing Approve.
          hostCoordinator.approveOnHost(challenge.shortAuthenticationString);
        },
        onHostPaired: (_, __) => hostPaired = true,
        onSecureMessage: (cleartext) async => cleartext.reversed.toList(),
      );
      final guestCoordinator = PairingTransportCoordinator(
        pairing: guestPairing,
      );

      try {
        final invitation = await hostCoordinator.startHosting(
          transport: hostTransport,
          workspaceId: 'private-workspace',
          bindAddress: InternetAddress.loopbackIPv4,
          publishBonjour: false,
        );
        final hostPort = hostTransport.listeningPort;
        expect(hostPort, isNotNull);

        await guestCoordinator.connect(
          transport: guestTransport,
          peerId: '127.0.0.1:$hostPort',
        );
        final guestVerification = await guestCoordinator.beginJoining(
          invitationCode: invitation.code,
        );
        expect(hostChallenge, isNotNull);
        expect(
          guestVerification.shortAuthenticationString,
          hostChallenge!.shortAuthenticationString,
        );

        await guestCoordinator.confirmJoining(
          displayedCode: guestVerification.shortAuthenticationString,
        );
        expect(hostPaired, isTrue);
        expect(hostStore.devices, isNotEmpty);
        expect(guestStore.devices, isNotEmpty);

        final cleartext = utf8.encode('private sync envelope');
        final reply = await guestCoordinator.sendSecureMessage(cleartext);
        expect(utf8.decode(reply), 'epolevne cnys etavirp');
      } finally {
        await guestCoordinator.dispose();
        await hostCoordinator.dispose();
        hostPairing.dispose();
        guestPairing.dispose();
      }
    },
  );

  test(
    'local TCP transport frames request and reply across repeated exchanges',
    () async {
      final server = LocalNetworkTransport(maxFrameBytes: 64 * 1024);
      final client = LocalNetworkTransport(maxFrameBytes: 64 * 1024);

      final port = await server.startHost(
        serviceName: 'Workday test host',
        bindAddress: InternetAddress.loopbackIPv4,
        publishBonjour: false,
        onFrame: (frame) async => Uint8List.fromList(frame.reversed.toList()),
      );

      try {
        await client.connect('127.0.0.1:$port');

        final first = List<int>.generate(4097, (index) => index % 251);
        final replyOne = await client.exchangeEncryptedFrames(first);
        expect(replyOne, first.reversed.toList());

        final second = List<int>.generate(8193, (index) => (index * 7) % 253);
        final replyTwo = await client.exchangeEncryptedFrames(second);
        expect(replyTwo, second.reversed.toList());
      } finally {
        await client.disconnect();
        await server.stopHost();
      }
    },
  );

  test(
    'local TCP transport protects payloads with the paired secure session',
    () async {
      final keyA = List<int>.generate(32, (index) => index + 1);
      final keyB = List<int>.generate(32, (index) => 255 - index);
      final prefixA = [1, 2, 3, 4];
      final prefixB = [5, 6, 7, 8];
      final transcript = List<int>.filled(32, 9);

      final hostSession = SecureSession(
        sendKey: keyB,
        receiveKey: keyA,
        sendNoncePrefix: prefixB,
        receiveNoncePrefix: prefixA,
        sendDirection: 'host-to-client',
        receiveDirection: 'client-to-host',
        transcriptHash: transcript,
      );
      final clientSession = SecureSession(
        sendKey: keyA,
        receiveKey: keyB,
        sendNoncePrefix: prefixA,
        receiveNoncePrefix: prefixB,
        sendDirection: 'client-to-host',
        receiveDirection: 'host-to-client',
        transcriptHash: transcript,
      );

      final server = LocalNetworkTransport(maxFrameBytes: 64 * 1024);
      final client = LocalNetworkTransport(maxFrameBytes: 64 * 1024);
      final port = await server.startHost(
        serviceName: 'Workday secure test host',
        bindAddress: InternetAddress.loopbackIPv4,
        publishBonjour: false,
        onFrame: secureFrameHandler(
          session: hostSession,
          onMessage: (cleartext) async => cleartext.reversed.toList(),
        ),
      );

      try {
        await client.connect('127.0.0.1:$port');
        final message = utf8.encode('private offline payload');
        final response = await client.exchangeSecureMessage(
          session: clientSession,
          plaintext: message,
        );
        expect(utf8.decode(response), 'daolyap enilffo etavirp');
      } finally {
        await client.disconnect();
        await server.stopHost();
        hostSession.close();
        clientSession.close();
      }
    },
  );

  test('local TCP transport rejects an invalid peer address', () async {
    final transport = LocalNetworkTransport();
    await expectLater(
      transport.connect('not-an-address'),
      throwsA(isA<FormatException>()),
    );
  });
}

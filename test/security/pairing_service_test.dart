import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:workday_continuity/security/pairing_service.dart';

class MemoryTrustedDeviceStore implements TrustedDeviceStore {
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
  late MemoryTrustedDeviceStore hostStore;
  late MemoryTrustedDeviceStore guestStore;
  late PairingService host;
  late PairingService guest;

  tearDown(() {
    host.dispose();
    guest.dispose();
  });

  setUp(() async {
    hostStore = MemoryTrustedDeviceStore();
    guestStore = MemoryTrustedDeviceStore();
    host = await PairingService.createForTest(
      deviceStore: hostStore,
      displayName: 'Host laptop',
    );
    guest = await PairingService.createForTest(
      deviceStore: guestStore,
      displayName: 'Guest phone',
    );
  });

  test('signed invitation rejects workspace tampering', () async {
    final invitation = await host.createInvitation(
      workspaceId: 'private-workspace',
    );
    final normalized = invitation.code.padRight(
      (invitation.code.length + 3) ~/ 4 * 4,
      '=',
    );
    final envelope =
        jsonDecode(utf8.decode(base64Url.decode(normalized)))
            as Map<String, dynamic>;
    final body = Map<String, dynamic>.from(envelope['body'] as Map);
    body['workspace'] = 'attacker-workspace';
    final altered = base64UrlEncode(
      utf8.encode(
        jsonEncode({'body': body, 'signature': envelope['signature']}),
      ),
    ).replaceAll('=', '');

    await expectLater(
      guest.createJoinRequest(invitationCode: altered),
      throwsA(isA<FormatException>()),
    );
  });

  test(
    'mutual approval establishes directional authenticated encryption',
    () async {
      final invitation = await host.createInvitation(
        workspaceId: 'workspace-7',
      );
      final joinRequest = await guest.createJoinRequest(
        invitationCode: invitation.code,
      );

      final challenge = await host.acceptJoinRequest(joinRequest.wireMessage);
      final guestVerification = await guest.verifyHostChallenge(
        invitationId: invitation.invitationId,
        wireMessage: challenge.wireMessage,
      );

      expect(
        guestVerification.shortAuthenticationString,
        challenge.shortAuthenticationString,
      );

      final guestConfirmation = await guest.createGuestConfirmation(
        invitationId: invitation.invitationId,
        displayedCode: guestVerification.shortAuthenticationString,
      );

      final hostApproval = await host.approveGuest(
        invitationId: invitation.invitationId,
        guestConfirmationWire: guestConfirmation,
        hostDisplayedCode: challenge.shortAuthenticationString,
      );
      final retriedHostApproval = await host.approveGuest(
        invitationId: invitation.invitationId,
        guestConfirmationWire: guestConfirmation,
        hostDisplayedCode: challenge.shortAuthenticationString,
      );
      expect(retriedHostApproval.wireMessage, hostApproval.wireMessage);
      expect(
        identical(retriedHostApproval.session, hostApproval.session),
        isTrue,
      );

      final guestFinalization = await guest.acceptHostApproval(
        invitationId: invitation.invitationId,
        wireMessage: hostApproval.wireMessage,
      );
      final retriedGuestFinalization = await guest.acceptHostApproval(
        invitationId: invitation.invitationId,
        wireMessage: hostApproval.wireMessage,
      );
      expect(
        retriedGuestFinalization.wireMessage,
        guestFinalization.wireMessage,
      );
      expect(
        identical(retriedGuestFinalization.session, guestFinalization.session),
        isTrue,
      );
      final guestSession = guestFinalization.session;

      // Neither side records the peer as trusted until it has verified the
      // other side's final acknowledgement.
      expect(hostStore.devices, isEmpty);
      expect(guestStore.devices, isEmpty);

      final hostAcknowledgement = await host.acceptGuestFinalAcknowledgement(
        invitationId: invitation.invitationId,
        wireMessage: guestFinalization.wireMessage,
      );
      expect(hostStore.devices, contains(joinRequest.deviceId));
      expect(guestStore.devices, isEmpty);

      // Re-delivery of the exact final receipt returns the cached signed ack.
      expect(
        await host.acceptGuestFinalAcknowledgement(
          invitationId: invitation.invitationId,
          wireMessage: guestFinalization.wireMessage,
        ),
        hostAcknowledgement,
      );

      await expectLater(
        guest.acceptHostPairingAcknowledgement(
          invitationId: invitation.invitationId,
          wireMessage: hostAcknowledgement.replaceFirst(
            '"paired":true',
            '"paired":false',
          ),
        ),
        throwsA(isA<FormatException>()),
      );
      expect(guestStore.devices, isEmpty);

      await guest.acceptHostPairingAcknowledgement(
        invitationId: invitation.invitationId,
        wireMessage: hostAcknowledgement,
      );
      expect(guestStore.devices, contains(invitation.hostDeviceId));

      final message = utf8.encode('encrypted test payload');
      final frame = await hostApproval.session.encryptFrame(message);
      final clear = await guestSession.decryptFrame(frame);
      expect(utf8.decode(clear), 'encrypted test payload');

      // The same authenticated frame cannot be accepted a second time.
      await expectLater(
        guestSession.decryptFrame(frame),
        throwsA(isA<FormatException>()),
      );

      final reply = utf8.encode('reply from guest');
      final encryptedReply = await guestSession.encryptFrame(reply);
      final decryptedReply = await hostApproval.session.decryptFrame(
        encryptedReply,
      );
      expect(utf8.decode(decryptedReply), 'reply from guest');

      hostApproval.session.close();
      guestSession.close();
    },
  );

  test('wrong human comparison code prevents guest confirmation', () async {
    final invitation = await host.createInvitation(workspaceId: 'workspace-8');
    final joinRequest = await guest.createJoinRequest(
      invitationCode: invitation.code,
    );
    final challenge = await host.acceptJoinRequest(joinRequest.wireMessage);
    await guest.verifyHostChallenge(
      invitationId: invitation.invitationId,
      wireMessage: challenge.wireMessage,
    );

    await expectLater(
      guest.createGuestConfirmation(
        invitationId: invitation.invitationId,
        displayedCode: 'not-the-code',
      ),
      throwsA(isA<FormatException>()),
    );
  });

  test('a second join request cannot consume the same invitation', () async {
    final invitation = await host.createInvitation(workspaceId: 'workspace-9');
    final joinRequest = await guest.createJoinRequest(
      invitationCode: invitation.code,
    );

    await host.acceptJoinRequest(joinRequest.wireMessage);
    await expectLater(
      host.acceptJoinRequest(joinRequest.wireMessage),
      throwsA(isA<StateError>()),
    );
  });
}

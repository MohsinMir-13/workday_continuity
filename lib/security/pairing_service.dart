import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart' as hash;
import 'package:cryptography/cryptography.dart';

import '../data/encrypted_database.dart';
import 'key_vault.dart';

const _protocolVersion = 1;
const _protocolName = 'workday-continuity-pairing-v1';
const _maxInvitationLifetime = Duration(minutes: 5);

abstract interface class TrustedDeviceStore {
  Future<void> saveTrustedDevice({
    required String deviceId,
    required String displayName,
    required String publicKeyBase64,
  });
}

/// Read access to devices that completed pairing and were not revoked.
abstract interface class TrustedDeviceDirectory {
  Future<TrustedDeviceRecord?> lookup(String deviceId);
}

class TrustedDeviceRecord {
  const TrustedDeviceRecord({
    required this.deviceId,
    required this.displayName,
    required this.publicKeyBase64,
  });
  final String deviceId;
  final String displayName;
  final String publicKeyBase64;
}

/// Adapter that persists only devices after both sides have completed the
/// authenticated approval exchange.
class DatabaseTrustedDeviceStore
    implements TrustedDeviceStore, TrustedDeviceDirectory {
  DatabaseTrustedDeviceStore(this.database);
  final EncryptedDatabase database;

  @override
  Future<TrustedDeviceRecord?> lookup(String deviceId) async {
    final row = database.activeTrustedDevice(deviceId);
    if (row == null) return null;
    return TrustedDeviceRecord(
      deviceId: row['id'] as String,
      displayName: row['display_name'] as String,
      publicKeyBase64: row['public_key'] as String,
    );
  }

  @override
  Future<void> saveTrustedDevice({
    required String deviceId,
    required String displayName,
    required String publicKeyBase64,
  }) async {
    database.saveTrustedDevice(
      id: deviceId,
      displayName: displayName,
      publicKey: publicKeyBase64,
    );
  }
}

class LocalDeviceIdentity {
  LocalDeviceIdentity._({
    required this.displayName,
    required this.signingKeyPair,
    required this.signingPublicKey,
    required this.deviceId,
  });

  final String displayName;
  final SimpleKeyPair signingKeyPair;
  final SimplePublicKey signingPublicKey;
  final String deviceId;

  static Future<LocalDeviceIdentity> fromVault({
    required KeyVault vault,
    required String displayName,
  }) async {
    final seed = await vault.identitySeed();
    final pair = await Ed25519().newKeyPairFromSeed(seed);
    final publicKey = await pair.extractPublicKey() as SimplePublicKey;
    return LocalDeviceIdentity._(
      displayName: displayName,
      signingKeyPair: pair,
      signingPublicKey: publicKey,
      deviceId: _deviceId(publicKey.bytes),
    );
  }

  /// In-memory identity factory for unit tests. Do not persist these keys.
  static Future<LocalDeviceIdentity> generateForTest(String displayName) async {
    final pair = await Ed25519().newKeyPair();
    final publicKey = await pair.extractPublicKey() as SimplePublicKey;
    return LocalDeviceIdentity._(
      displayName: displayName,
      signingKeyPair: pair,
      signingPublicKey: publicKey,
      deviceId: _deviceId(publicKey.bytes),
    );
  }
}

class PairingInvitation {
  const PairingInvitation({
    required this.code,
    required this.invitationId,
    required this.workspaceId,
    required this.hostDeviceId,
    required this.hostDisplayName,
    required this.expiresAt,
  });

  /// Base64URL-encoded signed invitation. Treat this as a short-lived secret.
  final String code;
  final String invitationId;
  final String workspaceId;
  final String hostDeviceId;
  final String hostDisplayName;
  final DateTime expiresAt;
}

class PairingJoinRequest {
  const PairingJoinRequest({
    required this.wireMessage,
    required this.invitationId,
    required this.deviceId,
    required this.displayName,
  });

  final String wireMessage;
  final String invitationId;
  final String deviceId;
  final String displayName;
}

class PairingChallenge {
  const PairingChallenge({
    required this.wireMessage,
    required this.invitationId,
    required this.shortAuthenticationString,
    required this.joiningDeviceId,
    required this.joiningDisplayName,
  });

  final String wireMessage;
  final String invitationId;
  final String shortAuthenticationString;
  final String joiningDeviceId;
  final String joiningDisplayName;
}

class PairingEstablished {
  const PairingEstablished({
    required this.wireMessage,
    required this.session,
    required this.deviceId,
    required this.displayName,
  });

  final String wireMessage;
  final SecureSession session;
  final String deviceId;
  final String displayName;
}

class PairingGuestFinalization {
  const PairingGuestFinalization({
    required this.wireMessage,
    required this.session,
  });
  final String wireMessage;
  final SecureSession session;
}

class JoinVerification {
  const JoinVerification({
    required this.invitationId,
    required this.shortAuthenticationString,
    required this.hostDeviceId,
    required this.hostDisplayName,
    this.workspaceId = '',
  });

  /// Workspace the host invited this device into (from the signed invitation).
  final String workspaceId;

  final String invitationId;
  final String shortAuthenticationString;
  final String hostDeviceId;
  final String hostDisplayName;
}

class PairingService {
  PairingService._({required this.identity, required this.deviceStore});

  final LocalDeviceIdentity identity;
  final TrustedDeviceStore deviceStore;

  final Map<String, _HostInvitationState> _hostInvitations = {};
  final Map<String, _HostApprovalState> _hostApprovals = {};
  final Map<String, _GuestJoinState> _guestJoins = {};
  final Map<String, _GuestApprovalState> _guestApprovals = {};
  bool _disposed = false;

  /// Call during app shutdown. Secret-bearing pairing state is deliberately
  /// process-local and is never persisted as a resumable invitation.
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    for (final state in _hostInvitations.values) {
      state.ephemeralKeyPair.destroy();
      _zero(state.invitationSecret);
    }
    for (final state in _hostApprovals.values) {
      if (!state.finalReceiptAccepted) state.session?.close();
      state.materials.destroy();
    }
    for (final state in _guestJoins.values) {
      state.ephemeralKeyPair.destroy();
      _zero(state.invitation.secret);
    }
    for (final state in _guestApprovals.values) {
      if (!state.completed) state.session?.close();
      state.materials.destroy();
    }
    _hostInvitations.clear();
    _hostApprovals.clear();
    _guestJoins.clear();
    _guestApprovals.clear();
    identity.signingKeyPair.destroy();
  }

  void _purgeExpired() {
    if (_disposed) throw StateError('Pairing service has been disposed.');
    final now = DateTime.now().toUtc();

    final expiredHostInvitations = _hostInvitations.entries
        .where((entry) => now.isAfter(entry.value.expiresAt))
        .toList();
    for (final entry in expiredHostInvitations) {
      entry.value.ephemeralKeyPair.destroy();
      _zero(entry.value.invitationSecret);
      _hostInvitations.remove(entry.key);
    }

    final expiredHostApprovals = _hostApprovals.entries
        .where((entry) => now.isAfter(entry.value.expiresAt))
        .toList();
    for (final entry in expiredHostApprovals) {
      if (!entry.value.finalReceiptAccepted) {
        entry.value.session?.close();
      }
      entry.value.materials.destroy();
      _hostApprovals.remove(entry.key);
    }

    final expiredGuestJoins = _guestJoins.entries
        .where((entry) => now.isAfter(entry.value.invitation.expiresAt))
        .toList();
    for (final entry in expiredGuestJoins) {
      entry.value.ephemeralKeyPair.destroy();
      _zero(entry.value.invitation.secret);
      _guestJoins.remove(entry.key);
    }

    final expiredGuestApprovals = _guestApprovals.entries
        .where((entry) => now.isAfter(entry.value.expiresAt))
        .toList();
    for (final entry in expiredGuestApprovals) {
      if (!entry.value.completed) entry.value.session?.close();
      entry.value.materials.destroy();
      _guestApprovals.remove(entry.key);
    }
  }

  static Future<PairingService> create({
    required KeyVault vault,
    required TrustedDeviceStore deviceStore,
    required String displayName,
  }) async {
    if (displayName.trim().isEmpty || displayName.trim().length > 64) {
      throw ArgumentError.value(
        displayName,
        'displayName',
        'Must be 1–64 characters.',
      );
    }
    final identity = await LocalDeviceIdentity.fromVault(
      vault: vault,
      displayName: displayName,
    );
    return PairingService._(identity: identity, deviceStore: deviceStore);
  }

  /// Test-only factory: generates an ephemeral identity that is not retained.
  static Future<PairingService> createForTest({
    required TrustedDeviceStore deviceStore,
    required String displayName,
  }) async {
    if (displayName.trim().isEmpty || displayName.trim().length > 64) {
      throw ArgumentError.value(
        displayName,
        'displayName',
        'Must be 1–64 characters.',
      );
    }
    final identity = await LocalDeviceIdentity.generateForTest(displayName);
    return PairingService._(identity: identity, deviceStore: deviceStore);
  }

  /// Explicitly cancels a host-side invitation or pending approval and wipes
  /// its ephemeral keys and derived material from this service instance.
  void cancelHostInvitation(String invitationId) {
    _purgeExpired();
    final invitation = _hostInvitations.remove(invitationId);
    if (invitation != null) {
      invitation.ephemeralKeyPair.destroy();
      _zero(invitation.invitationSecret);
    }
    final approval = _hostApprovals.remove(invitationId);
    if (approval != null) {
      approval.session?.close();
      approval.materials.destroy();
    }
  }

  /// Cancels a guest-side join attempt and wipes its ephemeral key material.
  void cancelGuestInvitation(String invitationId) {
    _purgeExpired();
    final join = _guestJoins.remove(invitationId);
    if (join != null) {
      join.ephemeralKeyPair.destroy();
      _zero(join.invitation.secret);
    }
    final approval = _guestApprovals.remove(invitationId);
    if (approval != null) {
      if (!approval.completed) approval.session?.close();
      approval.materials.destroy();
    }
  }

  Future<PairingInvitation> createInvitation({
    required String workspaceId,
    Duration lifetime = _maxInvitationLifetime,
  }) async {
    _purgeExpired();
    if (workspaceId.trim().isEmpty || workspaceId.trim().length > 128) {
      throw ArgumentError.value(
        workspaceId,
        'workspaceId',
        'Must be 1–128 characters.',
      );
    }
    if (lifetime <= Duration.zero || lifetime > _maxInvitationLifetime) {
      throw ArgumentError.value(
        lifetime,
        'lifetime',
        'Invitation lifetime must be between 1 second and 5 minutes.',
      );
    }

    final now = DateTime.now().toUtc();
    final expires = now.add(lifetime);
    final ephemeral = await X25519().newKeyPair();
    final ephemeralPublic =
        await ephemeral.extractPublicKey() as SimplePublicKey;
    final secret = _randomBytes(32);
    final invitationId = _randomToken(18);
    final hostNonce = _randomBytes(32);

    final body = <String, Object>{
      'v': _protocolVersion,
      'id': invitationId,
      'workspace': workspaceId,
      'host_device': identity.deviceId,
      'host_name': identity.displayName,
      'host_sign_pub': _b64(identity.signingPublicKey.bytes),
      'host_ephemeral_pub': _b64(ephemeralPublic.bytes),
      'host_nonce': _b64(hostNonce),
      'secret': _b64(secret),
      'issued_ms': now.millisecondsSinceEpoch,
      'expires_ms': expires.millisecondsSinceEpoch,
    };
    final signature = await Ed25519().sign(
      _canonicalBytes(body),
      keyPair: identity.signingKeyPair,
    );
    final envelope = <String, Object>{
      'body': body,
      'signature': _b64(signature.bytes),
    };

    final retainedBody = Map<String, Object>.from(body)..remove('secret');
    _hostInvitations[invitationId] = _HostInvitationState(
      body: retainedBody,
      ephemeralKeyPair: ephemeral,
      invitationSecret: secret,
      expiresAt: expires,
    );

    return PairingInvitation(
      code: _b64(utf8.encode(jsonEncode(envelope))),
      invitationId: invitationId,
      workspaceId: workspaceId,
      hostDeviceId: identity.deviceId,
      hostDisplayName: identity.displayName,
      expiresAt: expires,
    );
  }

  /// The joining device verifies the signed QR payload and creates a signed
  /// request using its own long-lived Ed25519 identity and a fresh X25519 key.
  Future<PairingJoinRequest> createJoinRequest({
    required String invitationCode,
    String? displayName,
  }) async {
    _purgeExpired();
    if (invitationCode.length > 4096) {
      throw const FormatException('Invitation code is too large.');
    }
    final invitation = await _decodeAndVerifyInvitation(invitationCode);
    final body = invitation.body;
    final invitationId = body['id'] as String;
    final ephemeral = await X25519().newKeyPair();
    final ephemeralPublic =
        await ephemeral.extractPublicKey() as SimplePublicKey;
    final clientNonce = _randomBytes(32);
    final joiningName = (displayName ?? identity.displayName).trim();
    if (joiningName.isEmpty || joiningName.length > 64) {
      throw ArgumentError.value(
        joiningName,
        'displayName',
        'Must be 1–64 characters.',
      );
    }

    final requestBody = <String, Object>{
      'v': _protocolVersion,
      'invite_id': invitationId,
      'device_id': identity.deviceId,
      'display_name': joiningName,
      'identity_public_key': _b64(identity.signingPublicKey.bytes),
      'ephemeral_public_key': _b64(ephemeralPublic.bytes),
      'client_nonce': _b64(clientNonce),
      'created_ms': DateTime.now().toUtc().millisecondsSinceEpoch,
    };
    final signature = await Ed25519().sign(
      _canonicalBytes(requestBody),
      keyPair: identity.signingKeyPair,
    );
    final wire = jsonEncode({
      'body': requestBody,
      'signature': _b64(signature.bytes),
    });

    _guestJoins[invitationId] = _GuestJoinState(
      invitation: invitation,
      ephemeralKeyPair: ephemeral,
      requestBody: requestBody,
      joiningName: joiningName,
    );

    return PairingJoinRequest(
      wireMessage: wire,
      invitationId: invitationId,
      deviceId: identity.deviceId,
      displayName: joiningName,
    );
  }

  /// Host validates the guest's identity signature and derives the same
  /// ephemeral shared secret. This does not yet trust the joining device.
  Future<PairingChallenge> acceptJoinRequest(String wireMessage) async {
    _purgeExpired();
    if (wireMessage.length > 16384) {
      throw const FormatException('Pairing request is too large.');
    }
    final envelope = _decodeObject(wireMessage);
    final requestBody = _map(envelope['body']);
    final invitationId = _requiredString(requestBody, 'invite_id');
    final hostState = _hostInvitations[invitationId];
    if (hostState == null || hostState.consumed) {
      throw StateError(
        'Invitation is unknown, already used or no longer active.',
      );
    }
    _requireNotExpired(hostState.expiresAt);
    // Burn the invitation before any await to make replay/concurrent use fail closed.
    hostState.consumed = true;

    if (_requiredInt(requestBody, 'v') != _protocolVersion) {
      throw const FormatException('Unsupported pairing request version.');
    }
    final displayName = _requiredString(requestBody, 'display_name');
    if (displayName.length > 64) {
      throw const FormatException('Joining device name is too long.');
    }
    final clientPublicBytes = _fromB64(
      _requiredString(requestBody, 'identity_public_key'),
    );
    if (clientPublicBytes.length != 32) {
      throw const FormatException('Joining device identity key is malformed.');
    }
    final clientEphemeralBytes = _fromB64(
      _requiredString(requestBody, 'ephemeral_public_key'),
    );
    if (clientEphemeralBytes.length != 32) {
      throw const FormatException('Joining device ephemeral key is malformed.');
    }
    final clientNonce = _fromB64(_requiredString(requestBody, 'client_nonce'));
    if (clientNonce.length != 32) {
      throw const FormatException('Joining device nonce is malformed.');
    }
    final requestCreated = DateTime.fromMillisecondsSinceEpoch(
      _requiredInt(requestBody, 'created_ms'),
      isUtc: true,
    );
    if (requestCreated.isBefore(
          DateTime.now().toUtc().subtract(_maxInvitationLifetime),
        ) ||
        requestCreated.isAfter(
          DateTime.now().toUtc().add(const Duration(seconds: 30)),
        )) {
      throw const FormatException('Pairing request time window is invalid.');
    }
    final clientDeviceId = _deviceId(clientPublicBytes);
    if (_requiredString(requestBody, 'device_id') != clientDeviceId) {
      throw const FormatException(
        'Joining device identity fingerprint mismatch.',
      );
    }

    final clientSigningPublic = SimplePublicKey(
      clientPublicBytes,
      type: KeyPairType.ed25519,
    );
    final requestSignature = Signature(
      _fromB64(_requiredString(envelope, 'signature')),
      publicKey: clientSigningPublic,
    );
    final requestValid = await Ed25519().verify(
      _canonicalBytes(requestBody),
      signature: requestSignature,
    );
    if (!requestValid)
      throw const FormatException('Joining device signature is invalid.');

    final clientEphemeral = SimplePublicKey(
      clientEphemeralBytes,
      type: KeyPairType.x25519,
    );
    final materials = await _deriveMaterials(
      ephemeralKeyPair: hostState.ephemeralKeyPair,
      remoteEphemeralPublicKey: clientEphemeral,
      invitationSecret: hostState.invitationSecret,
      hostNonce: _fromB64(_requiredString(hostState.body, 'host_nonce')),
      clientNonce: _fromB64(_requiredString(requestBody, 'client_nonce')),
      invitationBody: hostState.body,
      requestBody: requestBody,
    );
    final transcriptHash = materials.transcriptHash;
    final challengeCore = <String, Object>{
      'v': _protocolVersion,
      'invite_id': invitationId,
      'workspace': _requiredString(hostState.body, 'workspace'),
      'host_device': identity.deviceId,
      'host_name': identity.displayName,
      'guest_device': clientDeviceId,
      'transcript_hash': _b64(transcriptHash),
    };
    final mac = _hmac(materials.proofKey, _canonicalBytes(challengeCore));
    final signedChallenge = <String, Object>{
      ...challengeCore,
      'proof_mac': _b64(mac),
    };
    final signature = await Ed25519().sign(
      _canonicalBytes(signedChallenge),
      keyPair: identity.signingKeyPair,
    );

    hostState.ephemeralKeyPair.destroy();
    _zero(hostState.invitationSecret);
    _hostInvitations.remove(invitationId);
    _hostApprovals[invitationId] = _HostApprovalState(
      requestBody: requestBody,
      materials: materials,
      expiresAt: hostState.expiresAt,
    );

    return PairingChallenge(
      wireMessage: jsonEncode({
        'body': challengeCore,
        'proof_mac': _b64(mac),
        'signature': _b64(signature.bytes),
      }),
      invitationId: invitationId,
      shortAuthenticationString: _sas(materials.proofKey, transcriptHash),
      joiningDeviceId: clientDeviceId,
      joiningDisplayName: _requiredString(requestBody, 'display_name'),
    );
  }

  /// Guest checks the host signature, transcript binding and keyed proof.
  /// The returned six-digit string is compared by users on both devices.
  Future<JoinVerification> verifyHostChallenge({
    required String invitationId,
    required String wireMessage,
  }) async {
    _purgeExpired();
    final joinState = _guestJoins[invitationId];
    if (joinState == null || joinState.used) {
      throw StateError('There is no active join request for this invitation.');
    }
    _requireNotExpired(joinState.invitation.expiresAt);
    // A join request is one-shot. On any verification failure the guest must
    // restart pairing with a fresh host invitation.
    joinState.used = true;

    final envelope = _decodeObject(wireMessage);
    final core = _map(envelope['body']);
    if (_requiredString(core, 'invite_id') != invitationId ||
        _requiredString(core, 'guest_device') != identity.deviceId ||
        _requiredString(core, 'host_device') !=
            _requiredString(joinState.invitation.body, 'host_device') ||
        _requiredString(core, 'host_name') !=
            _requiredString(joinState.invitation.body, 'host_name') ||
        _requiredString(core, 'workspace') !=
            _requiredString(joinState.invitation.body, 'workspace')) {
      throw const FormatException(
        'Pairing challenge is for another device or workspace.',
      );
    }

    final hostPublicBytes = _fromB64(
      _requiredString(joinState.invitation.body, 'host_sign_pub'),
    );
    final challengeSignature = Signature(
      _fromB64(_requiredString(envelope, 'signature')),
      publicKey: SimplePublicKey(hostPublicBytes, type: KeyPairType.ed25519),
    );
    final signedCore = <String, Object>{
      ...core,
      'proof_mac': _requiredString(envelope, 'proof_mac'),
    };
    if (!await Ed25519().verify(
      _canonicalBytes(signedCore),
      signature: challengeSignature,
    )) {
      throw const FormatException('Host signature is invalid.');
    }

    final hostEphemeral = SimplePublicKey(
      _fromB64(
        _requiredString(joinState.invitation.body, 'host_ephemeral_pub'),
      ),
      type: KeyPairType.x25519,
    );
    final materials = await _deriveMaterials(
      ephemeralKeyPair: joinState.ephemeralKeyPair,
      remoteEphemeralPublicKey: hostEphemeral,
      invitationSecret: joinState.invitation.secret,
      hostNonce: _fromB64(
        _requiredString(joinState.invitation.body, 'host_nonce'),
      ),
      clientNonce: _fromB64(
        _requiredString(joinState.requestBody, 'client_nonce'),
      ),
      invitationBody: joinState.invitation.body,
      requestBody: joinState.requestBody,
    );

    if (!_constantTimeEquals(
      _fromB64(_requiredString(core, 'transcript_hash')),
      materials.transcriptHash,
    )) {
      throw const FormatException('Pairing transcript does not match.');
    }

    final expectedMac = _hmac(materials.proofKey, _canonicalBytes(core));
    final suppliedMac = _fromB64(_requiredString(envelope, 'proof_mac'));
    if (!_constantTimeEquals(expectedMac, suppliedMac)) {
      throw const FormatException('Pairing challenge authentication failed.');
    }

    joinState.ephemeralKeyPair.destroy();
    _zero(joinState.invitation.secret);
    _guestApprovals[invitationId] = _GuestApprovalState(
      materials: materials,
      expiresAt: joinState.invitation.expiresAt,
      hostDeviceId: _requiredString(core, 'host_device'),
      hostDisplayName: _requiredString(core, 'host_name'),
      hostPublicKey: hostPublicBytes,
    );

    return JoinVerification(
      invitationId: invitationId,
      shortAuthenticationString: _sas(
        materials.proofKey,
        materials.transcriptHash,
      ),
      hostDeviceId: _requiredString(core, 'host_device'),
      hostDisplayName: _requiredString(core, 'host_name'),
      workspaceId: _requiredString(core, 'workspace'),
    );
  }

  /// Joining user explicitly confirms that the six-digit comparison matches.
  /// Host must separately approve this signed confirmation before trust is saved.

  Future<String> createGuestConfirmation({
    required String invitationId,
    required String displayedCode,
  }) async {
    _purgeExpired();
    final state = _guestApprovals[invitationId];
    if (state == null) {
      throw StateError('There is no pending guest confirmation.');
    }
    _requireNotExpired(state.expiresAt);
    if (state.confirmed && state.guestConfirmationWire != null) {
      return state.guestConfirmationWire!;
    }
    if (state.confirmed) {
      throw StateError('Guest confirmation is already being processed.');
    }
    final expected = _sas(
      state.materials.proofKey,
      state.materials.transcriptHash,
    );
    if (!_constantTimeStringEquals(expected, displayedCode.trim())) {
      throw const FormatException('The displayed security codes do not match.');
    }

    final core = <String, Object>{
      'v': _protocolVersion,
      'invite_id': invitationId,
      'guest_device': identity.deviceId,
      'transcript_hash': _b64(state.materials.transcriptHash),
      'approved': true,
    };
    final mac = _hmac(state.materials.proofKey, _canonicalBytes(core));
    final signedCore = <String, Object>{...core, 'proof_mac': _b64(mac)};
    final signature = await Ed25519().sign(
      _canonicalBytes(signedCore),
      keyPair: identity.signingKeyPair,
    );
    state.confirmed = true;
    state.guestConfirmationWire = jsonEncode({
      'body': core,
      'proof_mac': _b64(mac),
      'signature': _b64(signature.bytes),
    });
    return state.guestConfirmationWire!;
  }

  /// Host verifies the guest's explicit confirmation and its local SAS
  /// comparison. Only then is a trusted-device record written.
  Future<PairingEstablished> approveGuest({
    required String invitationId,
    required String guestConfirmationWire,
    required String hostDisplayedCode,
  }) async {
    _purgeExpired();
    final state = _hostApprovals[invitationId];
    if (state == null) {
      throw StateError('There is no pending host approval.');
    }
    _requireNotExpired(state.expiresAt);
    if (state.approved &&
        state.hostApprovalWire != null &&
        state.session != null) {
      if (state.guestConfirmationWire != guestConfirmationWire) {
        throw const FormatException(
          'Retry does not match the original guest confirmation.',
        );
      }
      return PairingEstablished(
        wireMessage: state.hostApprovalWire!,
        session: state.session!,
        deviceId: _requiredString(state.requestBody, 'device_id'),
        displayName: _requiredString(state.requestBody, 'display_name'),
      );
    }
    if (state.approved) {
      throw StateError('Host approval is already being processed.');
    }
    final expected = _sas(
      state.materials.proofKey,
      state.materials.transcriptHash,
    );
    if (!_constantTimeStringEquals(expected, hostDisplayedCode.trim())) {
      throw const FormatException('The displayed security codes do not match.');
    }
    // Reserve this approval before the first cryptographic await.
    state.approved = true;

    final envelope = _decodeObject(guestConfirmationWire);
    final core = _map(envelope['body']);
    if (_requiredString(core, 'invite_id') != invitationId ||
        _requiredString(core, 'guest_device') !=
            _requiredString(state.requestBody, 'device_id') ||
        core['approved'] != true ||
        !_constantTimeEquals(
          _fromB64(_requiredString(core, 'transcript_hash')),
          state.materials.transcriptHash,
        )) {
      throw const FormatException(
        'Guest approval does not match this pairing session.',
      );
    }

    final guestPublicBytes = _fromB64(
      _requiredString(state.requestBody, 'identity_public_key'),
    );
    final guestSignature = Signature(
      _fromB64(_requiredString(envelope, 'signature')),
      publicKey: SimplePublicKey(guestPublicBytes, type: KeyPairType.ed25519),
    );
    final signedCore = <String, Object>{
      ...core,
      'proof_mac': _requiredString(envelope, 'proof_mac'),
    };
    if (!await Ed25519().verify(
      _canonicalBytes(signedCore),
      signature: guestSignature,
    )) {
      throw const FormatException('Guest approval signature is invalid.');
    }
    final expectedMac = _hmac(state.materials.proofKey, _canonicalBytes(core));
    if (!_constantTimeEquals(
      expectedMac,
      _fromB64(_requiredString(envelope, 'proof_mac')),
    )) {
      throw const FormatException('Guest approval authentication failed.');
    }

    final approvalCore = <String, Object>{
      'v': _protocolVersion,
      'invite_id': invitationId,
      'host_device': identity.deviceId,
      'guest_device': _requiredString(state.requestBody, 'device_id'),
      'transcript_hash': _b64(state.materials.transcriptHash),
      'approved': true,
    };
    final approvalMac = _hmac(
      state.materials.proofKey,
      _canonicalBytes(approvalCore),
    );
    final approvalSignedCore = <String, Object>{
      ...approvalCore,
      'proof_mac': _b64(approvalMac),
    };
    final signature = await Ed25519().sign(
      _canonicalBytes(approvalSignedCore),
      keyPair: identity.signingKeyPair,
    );

    state.guestConfirmationWire = guestConfirmationWire;
    final session = _hostSession(state.materials);
    state.session = session;
    // Keep approval state until the guest's signed final receipt arrives.
    // The guest is not yet a trusted peer at this point.
    state.hostApprovalWire = jsonEncode({
      'body': approvalCore,
      'proof_mac': _b64(approvalMac),
      'signature': _b64(signature.bytes),
    });
    _hostInvitations.remove(invitationId);

    return PairingEstablished(
      wireMessage: state.hostApprovalWire!,
      session: session,
      deviceId: _requiredString(state.requestBody, 'device_id'),
      displayName: _requiredString(state.requestBody, 'display_name'),
    );
  }

  /// Guest verifies the host's final signed approval and prepares a signed
  /// receipt. It does not persist the host as trusted until it receives the
  /// host's signed acknowledgement of that receipt.
  Future<PairingGuestFinalization> acceptHostApproval({
    required String invitationId,
    required String wireMessage,
  }) async {
    _purgeExpired();
    final state = _guestApprovals[invitationId];
    if (state == null || !state.confirmed || state.completed) {
      throw StateError('There is no confirmed guest pairing to finalize.');
    }
    _requireNotExpired(state.expiresAt);

    // Reuse the original receipt and session if the response was lost. This
    // keeps the final acknowledgement retry idempotent.
    if (state.finalReceiptWire != null && state.session != null) {
      if (state.hostApprovalWire != wireMessage) {
        throw const FormatException(
          'Retry does not match the original host approval.',
        );
      }
      return PairingGuestFinalization(
        wireMessage: state.finalReceiptWire!,
        session: state.session!,
      );
    }

    final envelope = _decodeObject(wireMessage);
    final core = _map(envelope['body']);
    if (_requiredString(core, 'invite_id') != invitationId ||
        _requiredString(core, 'guest_device') != identity.deviceId ||
        _requiredString(core, 'host_device') != state.hostDeviceId ||
        core['approved'] != true ||
        !_constantTimeEquals(
          _fromB64(_requiredString(core, 'transcript_hash')),
          state.materials.transcriptHash,
        )) {
      throw const FormatException(
        'Host approval does not match this pairing session.',
      );
    }

    final signature = Signature(
      _fromB64(_requiredString(envelope, 'signature')),
      publicKey: SimplePublicKey(
        state.hostPublicKey,
        type: KeyPairType.ed25519,
      ),
    );
    final signedCore = <String, Object>{
      ...core,
      'proof_mac': _requiredString(envelope, 'proof_mac'),
    };
    if (!await Ed25519().verify(
      _canonicalBytes(signedCore),
      signature: signature,
    )) {
      throw const FormatException('Host approval signature is invalid.');
    }
    final expectedMac = _hmac(state.materials.proofKey, _canonicalBytes(core));
    if (!_constantTimeEquals(
      expectedMac,
      _fromB64(_requiredString(envelope, 'proof_mac')),
    )) {
      throw const FormatException('Host approval authentication failed.');
    }

    final receiptCore = <String, Object>{
      'v': _protocolVersion,
      'invite_id': invitationId,
      'host_device': state.hostDeviceId,
      'guest_device': identity.deviceId,
      'transcript_hash': _b64(state.materials.transcriptHash),
      'received_and_accepted': true,
    };
    final receiptMac = _hmac(
      state.materials.proofKey,
      _canonicalBytes(receiptCore),
    );
    final receiptSignedCore = <String, Object>{
      ...receiptCore,
      'proof_mac': _b64(receiptMac),
    };
    final receiptSignature = await Ed25519().sign(
      _canonicalBytes(receiptSignedCore),
      keyPair: identity.signingKeyPair,
    );

    final receipt = jsonEncode({
      'body': receiptCore,
      'proof_mac': _b64(receiptMac),
      'signature': _b64(receiptSignature.bytes),
    });
    final session = _guestSession(state.materials);
    state.hostApprovalWire = wireMessage;
    state.finalReceiptWire = receipt;
    state.session = session;

    return PairingGuestFinalization(wireMessage: receipt, session: session);
  }

  /// Guest persists the host as trusted only after validating the host's final,
  /// signed acknowledgement that the host has stored this guest identity.
  Future<void> acceptHostPairingAcknowledgement({
    required String invitationId,
    required String wireMessage,
  }) async {
    _purgeExpired();
    final state = _guestApprovals[invitationId];
    if (state == null ||
        state.finalReceiptWire == null ||
        state.session == null ||
        state.completed) {
      throw StateError('There is no pending guest final receipt.');
    }
    _requireNotExpired(state.expiresAt);

    final envelope = _decodeObject(wireMessage);
    final core = _map(envelope['body']);
    if (_requiredInt(core, 'v') != _protocolVersion ||
        _requiredString(core, 'invite_id') != invitationId ||
        _requiredString(core, 'host_device') != state.hostDeviceId ||
        _requiredString(core, 'guest_device') != identity.deviceId ||
        core['paired'] != true ||
        !_constantTimeEquals(
          _fromB64(_requiredString(core, 'transcript_hash')),
          state.materials.transcriptHash,
        )) {
      throw const FormatException(
        'Host acknowledgement does not match this session.',
      );
    }

    final signature = Signature(
      _fromB64(_requiredString(envelope, 'signature')),
      publicKey: SimplePublicKey(
        state.hostPublicKey,
        type: KeyPairType.ed25519,
      ),
    );
    final signedCore = <String, Object>{
      ...core,
      'proof_mac': _requiredString(envelope, 'proof_mac'),
    };
    if (!await Ed25519().verify(
      _canonicalBytes(signedCore),
      signature: signature,
    )) {
      throw const FormatException('Host acknowledgement signature is invalid.');
    }
    final expectedMac = _hmac(state.materials.proofKey, _canonicalBytes(core));
    if (!_constantTimeEquals(
      expectedMac,
      _fromB64(_requiredString(envelope, 'proof_mac')),
    )) {
      throw const FormatException(
        'Host acknowledgement authentication failed.',
      );
    }

    await deviceStore.saveTrustedDevice(
      deviceId: state.hostDeviceId,
      displayName: state.hostDisplayName,
      publicKeyBase64: _b64(state.hostPublicKey),
    );
    state.completed = true;
    state.materials.destroy();
    // The SecureSession is now owned by PairingTransportCoordinator.
    _guestApprovals.remove(invitationId);
    _guestJoins.remove(invitationId);
  }

  /// Host accepts the guest's signed final receipt and only then commits
  /// the guest to the trusted-device registry.

  Future<String> acceptGuestFinalAcknowledgement({
    required String invitationId,
    required String wireMessage,
  }) async {
    _purgeExpired();
    final state = _hostApprovals[invitationId];
    if (state == null || !state.approved) {
      throw StateError('There is no pending host-side final receipt.');
    }
    _requireNotExpired(state.expiresAt);
    if (state.finalReceiptAccepted && state.acknowledgementWire != null) {
      if (state.guestFinalReceiptWire != wireMessage) {
        throw const FormatException(
          'Retry does not match the original guest receipt.',
        );
      }
      return state.acknowledgementWire!;
    }

    final envelope = _decodeObject(wireMessage);
    final core = _map(envelope['body']);
    if (_requiredInt(core, 'v') != _protocolVersion ||
        _requiredString(core, 'invite_id') != invitationId ||
        _requiredString(core, 'host_device') != identity.deviceId ||
        _requiredString(core, 'guest_device') !=
            _requiredString(state.requestBody, 'device_id') ||
        core['received_and_accepted'] != true ||
        !_constantTimeEquals(
          _fromB64(_requiredString(core, 'transcript_hash')),
          state.materials.transcriptHash,
        )) {
      throw const FormatException(
        'Guest final receipt does not match this session.',
      );
    }

    final guestPublicBytes = _fromB64(
      _requiredString(state.requestBody, 'identity_public_key'),
    );
    final receiptSignature = Signature(
      _fromB64(_requiredString(envelope, 'signature')),
      publicKey: SimplePublicKey(guestPublicBytes, type: KeyPairType.ed25519),
    );
    final signedCore = <String, Object>{
      ...core,
      'proof_mac': _requiredString(envelope, 'proof_mac'),
    };
    if (!await Ed25519().verify(
      _canonicalBytes(signedCore),
      signature: receiptSignature,
    )) {
      throw const FormatException('Guest final receipt signature is invalid.');
    }

    final expectedMac = _hmac(state.materials.proofKey, _canonicalBytes(core));
    if (!_constantTimeEquals(
      expectedMac,
      _fromB64(_requiredString(envelope, 'proof_mac')),
    )) {
      throw const FormatException('Guest final receipt authentication failed.');
    }

    final acknowledgementCore = <String, Object>{
      'v': _protocolVersion,
      'invite_id': invitationId,
      'host_device': identity.deviceId,
      'guest_device': _requiredString(state.requestBody, 'device_id'),
      'transcript_hash': _b64(state.materials.transcriptHash),
      'paired': true,
    };
    final acknowledgementMac = _hmac(
      state.materials.proofKey,
      _canonicalBytes(acknowledgementCore),
    );
    final acknowledgementSignedCore = <String, Object>{
      ...acknowledgementCore,
      'proof_mac': _b64(acknowledgementMac),
    };
    final acknowledgementSignature = await Ed25519().sign(
      _canonicalBytes(acknowledgementSignedCore),
      keyPair: identity.signingKeyPair,
    );
    final acknowledgement = jsonEncode({
      'body': acknowledgementCore,
      'proof_mac': _b64(acknowledgementMac),
      'signature': _b64(acknowledgementSignature.bytes),
    });

    // Commit trust only after the authenticated acknowledgement has been
    // fully constructed. If persistence fails, do not report pairing success.
    await deviceStore.saveTrustedDevice(
      deviceId: _requiredString(state.requestBody, 'device_id'),
      displayName: _requiredString(state.requestBody, 'display_name'),
      publicKeyBase64: _requiredString(
        state.requestBody,
        'identity_public_key',
      ),
    );

    state.finalReceiptAccepted = true;
    state.guestFinalReceiptWire = wireMessage;
    state.acknowledgementWire = acknowledgement;
    state.materials.destroy();
    // Keep only the cached signed acknowledgement until the invitation expires.
    // The coordinator owns the established SecureSession.
    return acknowledgement;
  }

  Future<_DecodedInvitation> _decodeAndVerifyInvitation(String code) async {
    final envelope = _decodeObject(utf8.decode(_fromB64(code)));
    final body = _map(envelope['body']);
    if (_requiredInt(body, 'v') != _protocolVersion) {
      throw const FormatException('Unsupported invitation version.');
    }
    final expires = DateTime.fromMillisecondsSinceEpoch(
      _requiredInt(body, 'expires_ms'),
      isUtc: true,
    );
    final issued = DateTime.fromMillisecondsSinceEpoch(
      _requiredInt(body, 'issued_ms'),
      isUtc: true,
    );
    _requireNotExpired(expires);
    final now = DateTime.now().toUtc();
    if (issued.isAfter(now.add(const Duration(seconds: 30))) ||
        expires.difference(issued) > _maxInvitationLifetime) {
      throw const FormatException('Invitation time window is invalid.');
    }

    final hostPublicBytes = _fromB64(_requiredString(body, 'host_sign_pub'));
    if (hostPublicBytes.length != 32) {
      throw const FormatException('Host signing key is malformed.');
    }
    final hostDeviceId = _deviceId(hostPublicBytes);
    if (hostDeviceId != _requiredString(body, 'host_device')) {
      throw const FormatException('Host identity fingerprint mismatch.');
    }
    final signature = Signature(
      _fromB64(_requiredString(envelope, 'signature')),
      publicKey: SimplePublicKey(hostPublicBytes, type: KeyPairType.ed25519),
    );
    if (!await Ed25519().verify(_canonicalBytes(body), signature: signature)) {
      throw const FormatException('Invitation signature is invalid.');
    }
    final hostEphemeral = _fromB64(_requiredString(body, 'host_ephemeral_pub'));
    final hostNonce = _fromB64(_requiredString(body, 'host_nonce'));
    final secret = _fromB64(_requiredString(body, 'secret'));
    if (hostEphemeral.length != 32 ||
        hostNonce.length != 32 ||
        secret.length != 32) {
      throw const FormatException(
        'Invitation cryptographic material is malformed.',
      );
    }
    final retainedBody = Map<String, Object>.from(body)..remove('secret');
    return _DecodedInvitation(
      body: retainedBody,
      secret: secret,
      expiresAt: expires,
    );
  }

  Future<_DerivedMaterials> _deriveMaterials({
    required SimpleKeyPair ephemeralKeyPair,
    required SimplePublicKey remoteEphemeralPublicKey,
    required List<int> invitationSecret,
    required List<int> hostNonce,
    required List<int> clientNonce,
    required Map<String, Object> invitationBody,
    required Map<String, Object> requestBody,
  }) async {
    final shared = await X25519().sharedSecretKey(
      keyPair: ephemeralKeyPair,
      remotePublicKey: remoteEphemeralPublicKey,
    );
    final sharedBytes = List<int>.of(await shared.extractBytes());
    final transcript = _canonicalBytes({
      'invitation': invitationBody,
      'join_request': requestBody,
    });
    final transcriptHash = hash.sha256.convert(transcript).bytes;
    final salt = hash.sha256.convert([...hostNonce, ...clientNonce]).bytes;
    final inputKeyMaterial = SecretKey([...sharedBytes, ...invitationSecret]);
    _zero(sharedBytes);
    final expanded = await Hkdf(hmac: Hmac.sha256(), outputLength: 104)
        .deriveKey(
          secretKey: inputKeyMaterial,
          nonce: salt,
          info: [...utf8.encode(_protocolName), ...transcriptHash],
        );
    final bytes = List<int>.of(await expanded.extractBytes());
    if (shared is SecretKeyData) shared.destroy();
    if (inputKeyMaterial is SecretKeyData) inputKeyMaterial.destroy();
    if (expanded is SecretKeyData) expanded.destroy();
    final materials = _DerivedMaterials(
      clientToHostKey: bytes.sublist(0, 32),
      hostToClientKey: bytes.sublist(32, 64),
      clientToHostNoncePrefix: bytes.sublist(64, 68),
      hostToClientNoncePrefix: bytes.sublist(68, 72),
      proofKey: bytes.sublist(72, 104),
      transcriptHash: transcriptHash,
    );
    _zero(bytes);
    return materials;
  }

  SecureSession _hostSession(_DerivedMaterials m) => SecureSession(
    sendKey: m.hostToClientKey,
    receiveKey: m.clientToHostKey,
    sendNoncePrefix: m.hostToClientNoncePrefix,
    receiveNoncePrefix: m.clientToHostNoncePrefix,
    sendDirection: 'host-to-client',
    receiveDirection: 'client-to-host',
    transcriptHash: m.transcriptHash,
  );

  SecureSession _guestSession(_DerivedMaterials m) => SecureSession(
    sendKey: m.clientToHostKey,
    receiveKey: m.hostToClientKey,
    sendNoncePrefix: m.clientToHostNoncePrefix,
    receiveNoncePrefix: m.hostToClientNoncePrefix,
    sendDirection: 'client-to-host',
    receiveDirection: 'host-to-client',
    transcriptHash: m.transcriptHash,
  );
}

class SecureSession {
  SecureSession({
    required List<int> sendKey,
    required List<int> receiveKey,
    required List<int> sendNoncePrefix,
    required List<int> receiveNoncePrefix,
    required this.sendDirection,
    required this.receiveDirection,
    required List<int> transcriptHash,
  }) : _sendKey = SecretKeyData(sendKey.toList(), overwriteWhenDestroyed: true),
       _receiveKey = SecretKeyData(
         receiveKey.toList(),
         overwriteWhenDestroyed: true,
       ),
       _sendNoncePrefix = List<int>.unmodifiable(sendNoncePrefix),
       _receiveNoncePrefix = List<int>.unmodifiable(receiveNoncePrefix),
       _transcriptHash = List<int>.unmodifiable(transcriptHash) {
    if (sendKey.length != 32 ||
        receiveKey.length != 32 ||
        sendNoncePrefix.length != 4 ||
        receiveNoncePrefix.length != 4 ||
        transcriptHash.length != 32) {
      throw ArgumentError('Invalid secure-session key or nonce size.');
    }
  }

  final SecretKeyData _sendKey;
  final SecretKeyData _receiveKey;
  final List<int> _sendNoncePrefix;
  final List<int> _receiveNoncePrefix;
  final List<int> _transcriptHash;
  final String sendDirection;
  final String receiveDirection;

  BigInt _sendSequence = BigInt.zero;
  BigInt _receiveSequence = BigInt.zero;
  Future<void> _sendQueue = Future<void>.value();
  Future<void> _receiveQueue = Future<void>.value();
  bool _closed = false;

  /// AES-256-GCM frame with strict monotonically increasing sequence numbers.
  /// Callers must send frames in order over a reliable stream. Out-of-order
  /// frames are rejected rather than buffered.
  Future<String> encryptFrame(List<int> plaintext) {
    final input = List<int>.of(plaintext);
    final result = Completer<String>();
    _sendQueue = _sendQueue.then((_) async {
      try {
        result.complete(await _encryptFrameNow(input));
      } catch (error, stackTrace) {
        result.completeError(error, stackTrace);
      } finally {
        _zero(input);
      }
    });
    return result.future;
  }

  Future<String> _encryptFrameNow(List<int> plaintext) async {
    _requireOpen();
    if (plaintext.length > 1024 * 1024) {
      throw ArgumentError('Secure-session message exceeds 1 MiB.');
    }
    _checkSequence(_sendSequence);
    final sequenceBytes = _uint64Bytes(_sendSequence);
    final nonce = [..._sendNoncePrefix, ...sequenceBytes];
    final aad = [
      ..._transcriptHash,
      ...utf8.encode(sendDirection),
      ...sequenceBytes,
    ];
    final box = await AesGcm.with256bits().encrypt(
      plaintext,
      secretKey: _sendKey,
      nonce: nonce,
      aad: aad,
    );
    final frame = <String, Object>{
      'v': 1,
      'seq': _b64(sequenceBytes),
      'ciphertext': _b64(box.cipherText),
      'mac': _b64(box.mac.bytes),
    };
    _sendSequence += BigInt.one;
    return jsonEncode(frame);
  }

  Future<List<int>> decryptFrame(String frameText) {
    final result = Completer<List<int>>();
    _receiveQueue = _receiveQueue.then((_) async {
      try {
        result.complete(await _decryptFrameNow(frameText));
      } catch (error, stackTrace) {
        result.completeError(error, stackTrace);
      }
    });
    return result.future;
  }

  Future<List<int>> _decryptFrameNow(String frameText) async {
    _requireOpen();
    if (frameText.length > 2 * 1024 * 1024) {
      throw const FormatException('Encrypted frame exceeds the size limit.');
    }
    final frame = _decodeObject(frameText);
    if (_requiredInt(frame, 'v') != 1) {
      throw const FormatException('Unsupported encrypted frame version.');
    }
    final sequenceBytes = _fromB64(_requiredString(frame, 'seq'));
    if (sequenceBytes.length != 8 ||
        !_constantTimeEquals(sequenceBytes, _uint64Bytes(_receiveSequence))) {
      throw const FormatException(
        'Encrypted frame is replayed or out of sequence.',
      );
    }
    final nonce = [..._receiveNoncePrefix, ...sequenceBytes];
    final box = SecretBox(
      _fromB64(_requiredString(frame, 'ciphertext')),
      nonce: nonce,
      mac: Mac(_fromB64(_requiredString(frame, 'mac'))),
    );
    final aad = [
      ..._transcriptHash,
      ...utf8.encode(receiveDirection),
      ...sequenceBytes,
    ];
    // Do not advance the receive counter unless the AEAD tag verifies.
    final clear = await AesGcm.with256bits().decrypt(
      box,
      secretKey: _receiveKey,
      aad: aad,
    );
    _receiveSequence += BigInt.one;
    return clear;
  }

  void close() {
    if (_closed) return;
    _sendKey.destroy();
    _receiveKey.destroy();
    _closed = true;
  }

  void _requireOpen() {
    if (_closed) throw StateError('Secure session is closed.');
  }

  void _checkSequence(BigInt value) {
    if (value > BigInt.parse('18446744073709551615')) {
      close();
      throw StateError('Secure-session sequence space exhausted.');
    }
  }
}

class _HostInvitationState {
  _HostInvitationState({
    required this.body,
    required this.ephemeralKeyPair,
    required this.invitationSecret,
    required this.expiresAt,
  });
  final Map<String, Object> body;
  final SimpleKeyPair ephemeralKeyPair;
  final List<int> invitationSecret;
  final DateTime expiresAt;
  bool consumed = false;
}

class _HostApprovalState {
  _HostApprovalState({
    required this.requestBody,
    required this.materials,
    required this.expiresAt,
  });
  final Map<String, Object> requestBody;
  final _DerivedMaterials materials;
  final DateTime expiresAt;
  bool approved = false;
  bool finalReceiptAccepted = false;
  String? guestConfirmationWire;
  String? hostApprovalWire;
  String? guestFinalReceiptWire;
  String? acknowledgementWire;
  SecureSession? session;
}

class _GuestJoinState {
  _GuestJoinState({
    required this.invitation,
    required this.ephemeralKeyPair,
    required this.requestBody,
    required this.joiningName,
  });
  final _DecodedInvitation invitation;
  final SimpleKeyPair ephemeralKeyPair;
  final Map<String, Object> requestBody;
  final String joiningName;
  bool used = false;
}

class _GuestApprovalState {
  _GuestApprovalState({
    required this.materials,
    required this.expiresAt,
    required this.hostDeviceId,
    required this.hostDisplayName,
    required this.hostPublicKey,
  });
  final _DerivedMaterials materials;
  final DateTime expiresAt;
  final String hostDeviceId;
  final String hostDisplayName;
  final List<int> hostPublicKey;
  bool confirmed = false;
  bool completed = false;
  String? guestConfirmationWire;
  String? hostApprovalWire;
  String? finalReceiptWire;
  SecureSession? session;
}

class _DecodedInvitation {
  const _DecodedInvitation({
    required this.body,
    required this.secret,
    required this.expiresAt,
  });
  final Map<String, Object> body;
  final List<int> secret;
  final DateTime expiresAt;
}

class _DerivedMaterials {
  const _DerivedMaterials({
    required this.clientToHostKey,
    required this.hostToClientKey,
    required this.clientToHostNoncePrefix,
    required this.hostToClientNoncePrefix,
    required this.proofKey,
    required this.transcriptHash,
  });
  final List<int> clientToHostKey;
  final List<int> hostToClientKey;
  final List<int> clientToHostNoncePrefix;
  final List<int> hostToClientNoncePrefix;
  final List<int> proofKey;
  final List<int> transcriptHash;

  void destroy() {
    _zero(clientToHostKey);
    _zero(hostToClientKey);
    _zero(clientToHostNoncePrefix);
    _zero(hostToClientNoncePrefix);
    _zero(proofKey);
  }
}

void _zero(List<int> bytes) {
  for (var index = 0; index < bytes.length; index++) {
    bytes[index] = 0;
  }
}

Map<String, Object?> _decodeObject(String encoded) {
  if (encoded.length > 2 * 1024 * 1024) {
    throw const FormatException('Protocol message exceeds the size limit.');
  }
  final decoded = jsonDecode(encoded);
  if (decoded is! Map) {
    throw const FormatException('Expected a JSON object.');
  }
  return Map<String, Object?>.from(decoded);
}

Map<String, Object> _map(Object? value) {
  if (value is! Map) throw const FormatException('Malformed pairing message.');
  final result = <String, Object>{};
  for (final entry in value.entries) {
    final item = entry.value;
    if (item == null) {
      throw const FormatException(
        'Null values are not allowed in protocol messages.',
      );
    }
    result[entry.key.toString()] = item as Object;
  }
  return result;
}

String _requiredString(Map<String, Object?> map, String key) {
  final value = map[key];
  if (value is! String || value.isEmpty) {
    throw FormatException('Missing or invalid "$key".');
  }
  return value;
}

int _requiredInt(Map<String, Object?> map, String key) {
  final value = map[key];
  if (value is! int) throw FormatException('Missing or invalid "$key".');
  return value;
}

List<int> _randomBytes(int count) {
  final random = Random.secure();
  return List<int>.generate(count, (_) => random.nextInt(256));
}

String _randomToken(int bytes) => _b64(_randomBytes(bytes));

String _deviceId(List<int> publicKey) =>
    hash.sha256.convert(publicKey).toString().substring(0, 32);

List<int> _hmac(List<int> key, List<int> message) =>
    hash.Hmac(hash.sha256, key).convert(message).bytes;

bool _constantTimeEquals(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  var difference = 0;
  for (var i = 0; i < a.length; i++) {
    difference |= a[i] ^ b[i];
  }
  return difference == 0;
}

bool _constantTimeStringEquals(String a, String b) =>
    _constantTimeEquals(utf8.encode(a), utf8.encode(b));

List<int> _canonicalBytes(Object value) =>
    utf8.encode(jsonEncode(_canonicalize(value)));

Object? _canonicalize(Object? value) {
  if (value is Map) {
    final keys = value.keys.map((key) => key.toString()).toList()..sort();
    return <String, Object?>{
      for (final key in keys) key: _canonicalize(value[key]),
    };
  }
  if (value is List) return value.map(_canonicalize).toList();
  return value;
}

String _b64(List<int> bytes) => base64UrlEncode(bytes).replaceAll('=', '');

List<int> _fromB64(String value) {
  final normalized = value.padRight((value.length + 3) ~/ 4 * 4, '=');
  return base64Url.decode(normalized);
}

String _sas(List<int> proofKey, List<int> transcriptHash) {
  final digest = _hmac(proofKey, [
    ...transcriptHash,
    ...utf8.encode('sas-code'),
  ]);
  final number =
      ((digest[0] << 24) | (digest[1] << 16) | (digest[2] << 8) | digest[3]) %
      1000000;
  return number.toString().padLeft(6, '0');
}

List<int> _uint64Bytes(BigInt value) {
  final result = List<int>.filled(8, 0);
  var remaining = value;
  for (var index = 7; index >= 0; index--) {
    result[index] = (remaining & BigInt.from(255)).toInt();
    remaining >>= 8;
  }
  return result;
}

void _requireNotExpired(DateTime expiry) {
  if (DateTime.now().toUtc().isAfter(expiry)) {
    throw const FormatException('Pairing invitation has expired.');
  }
}

// ---------------------------------------------------------------------------
// Reconnecting devices that are already trusted
//
// Pairing (above) is only needed once. Afterwards two trusted devices open a
// fresh encrypted session with a two-message signed Diffie-Hellman exchange:
//
//   initiator -> responder : hello  {ids, ephemeral X25519 key, nonce, time}  signed
//   responder -> initiator : accept {ids, ephemeral key, nonce, hash(hello)}  signed
//
// Each side verifies the other's Ed25519 signature against the public key that
// was stored when the device was approved (never against a key in the message),
// requires the device to be non-revoked, and derives directional AES-256-GCM
// keys with HKDF over both nonces and the full transcript. Ephemeral keys are
// destroyed after use, so a later compromise does not reveal past sessions.
// This is application protocol code and has not been independently reviewed.
// ---------------------------------------------------------------------------

const _trustedProtocolName = 'workday-continuity-trusted-session-v1';
const _handshakeSkew = Duration(minutes: 2);
const _maxRememberedNonces = 512;

class PendingTrustedHello {
  const PendingTrustedHello({
    required this.wire,
    required this.body,
    required this.ephemeral,
  });
  final String wire;
  final Map<String, Object> body;
  final SimpleKeyPair ephemeral;
}

class TrustedSessionResult {
  const TrustedSessionResult({
    required this.session,
    required this.peerDeviceId,
    required this.peerDisplayName,
    this.wire,
  });
  final SecureSession session;
  final String peerDeviceId;
  final String peerDisplayName;

  /// Response message to send back (responder side only).
  final String? wire;
}

class TrustedSessionHandshake {
  TrustedSessionHandshake({required this.identity, required this.directory});

  final LocalDeviceIdentity identity;
  final TrustedDeviceDirectory directory;
  final Map<String, int> _seenNonces = {};

  Future<PendingTrustedHello> createHello() async {
    final ephemeral = await X25519().newKeyPair();
    final ephemeralPublic =
        await ephemeral.extractPublicKey() as SimplePublicKey;
    final body = <String, Object>{
      'v': 1,
      'type': 'hello',
      'device': identity.deviceId,
      'pub': _b64(identity.signingPublicKey.bytes),
      'eph': _b64(ephemeralPublic.bytes),
      'nonce': _b64(_randomBytes(32)),
      'ts': DateTime.now().toUtc().millisecondsSinceEpoch,
    };
    final signature = await Ed25519().sign(
      _canonicalBytes(body),
      keyPair: identity.signingKeyPair,
    );
    return PendingTrustedHello(
      wire: jsonEncode({'body': body, 'sig': _b64(signature.bytes)}),
      body: body,
      ephemeral: ephemeral,
    );
  }

  /// Responder: validates the hello and returns the accept message plus the
  /// new session. Throws [FormatException] for any invalid or untrusted hello.
  Future<TrustedSessionResult> respond(String helloWire) async {
    final envelope = _decodeObject(helloWire);
    final body = _map(envelope['body']);
    if (_requiredInt(body, 'v') != 1 ||
        _requiredString(body, 'type') != 'hello') {
      throw const FormatException('Unsupported handshake message.');
    }
    _checkFresh(_requiredInt(body, 'ts'));
    final peer = await _authenticatePeer(
      body: body,
      signature: _requiredString(envelope, 'sig'),
    );
    final nonce = _fromB64(_requiredString(body, 'nonce'));
    final peerEphemeral = _fromB64(_requiredString(body, 'eph'));
    if (nonce.length != 32 || peerEphemeral.length != 32) {
      throw const FormatException('Handshake key material is malformed.');
    }
    _rememberNonce(_requiredString(body, 'nonce'));

    final ephemeral = await X25519().newKeyPair();
    final ephemeralPublic =
        await ephemeral.extractPublicKey() as SimplePublicKey;
    final acceptBody = <String, Object>{
      'v': 1,
      'type': 'accept',
      'device': identity.deviceId,
      'peer': peer.deviceId,
      'pub': _b64(identity.signingPublicKey.bytes),
      'eph': _b64(ephemeralPublic.bytes),
      'nonce': _b64(_randomBytes(32)),
      'hello': _b64(hash.sha256.convert(_canonicalBytes(body)).bytes),
      'ts': DateTime.now().toUtc().millisecondsSinceEpoch,
    };
    final signature = await Ed25519().sign(
      _canonicalBytes(acceptBody),
      keyPair: identity.signingKeyPair,
    );
    final session = await _deriveSession(
      ephemeral: ephemeral,
      remoteEphemeral: peerEphemeral,
      helloBody: body,
      acceptBody: acceptBody,
      initiator: false,
    );
    return TrustedSessionResult(
      session: session,
      peerDeviceId: peer.deviceId,
      peerDisplayName: peer.displayName,
      wire: jsonEncode({'body': acceptBody, 'sig': _b64(signature.bytes)}),
    );
  }

  /// Initiator: validates the accept message and opens the session.
  Future<TrustedSessionResult> finish(
    PendingTrustedHello hello,
    String acceptWire, {
    String? expectedPeerId,
  }) async {
    try {
      final envelope = _decodeObject(acceptWire);
      final body = _map(envelope['body']);
      if (_requiredInt(body, 'v') != 1 ||
          _requiredString(body, 'type') != 'accept') {
        throw const FormatException('Unsupported handshake response.');
      }
      _checkFresh(_requiredInt(body, 'ts'));
      if (_requiredString(body, 'peer') != identity.deviceId) {
        throw const FormatException(
          'Handshake response is for another device.',
        );
      }
      final peer = await _authenticatePeer(
        body: body,
        signature: _requiredString(envelope, 'sig'),
      );
      if (expectedPeerId != null && peer.deviceId != expectedPeerId) {
        throw const FormatException(
          'Connected to a different device than expected.',
        );
      }
      final expectedHash = hash.sha256
          .convert(_canonicalBytes(hello.body))
          .bytes;
      if (!_constantTimeEquals(
        _fromB64(_requiredString(body, 'hello')),
        expectedHash,
      )) {
        throw const FormatException(
          'Handshake response does not match this request.',
        );
      }
      final peerEphemeral = _fromB64(_requiredString(body, 'eph'));
      if (peerEphemeral.length != 32 ||
          _fromB64(_requiredString(body, 'nonce')).length != 32) {
        throw const FormatException('Handshake key material is malformed.');
      }
      final session = await _deriveSession(
        ephemeral: hello.ephemeral,
        remoteEphemeral: peerEphemeral,
        helloBody: hello.body,
        acceptBody: body,
        initiator: true,
      );
      return TrustedSessionResult(
        session: session,
        peerDeviceId: peer.deviceId,
        peerDisplayName: peer.displayName,
      );
    } catch (_) {
      hello.ephemeral.destroy();
      rethrow;
    }
  }

  Future<TrustedDeviceRecord> _authenticatePeer({
    required Map<String, Object> body,
    required String signature,
  }) async {
    final peerId = _requiredString(body, 'device');
    if (peerId == identity.deviceId) {
      throw const FormatException(
        'A device cannot open a session with itself.',
      );
    }
    final record = await directory.lookup(peerId);
    if (record == null)
      throw const FormatException('Unknown or revoked device.');
    final storedKey = _fromB64(record.publicKeyBase64);
    if (storedKey.length != 32 || _deviceId(storedKey) != peerId) {
      throw const FormatException('Stored device identity is inconsistent.');
    }
    if (!_constantTimeEquals(
      _fromB64(_requiredString(body, 'pub')),
      storedKey,
    )) {
      throw const FormatException('Device key does not match the trusted key.');
    }
    final valid = await Ed25519().verify(
      _canonicalBytes(body),
      signature: Signature(
        _fromB64(signature),
        publicKey: SimplePublicKey(storedKey, type: KeyPairType.ed25519),
      ),
    );
    if (!valid) throw const FormatException('Handshake signature is invalid.');
    return record;
  }

  Future<SecureSession> _deriveSession({
    required SimpleKeyPair ephemeral,
    required List<int> remoteEphemeral,
    required Map<String, Object> helloBody,
    required Map<String, Object> acceptBody,
    required bool initiator,
  }) async {
    final shared = await X25519().sharedSecretKey(
      keyPair: ephemeral,
      remotePublicKey: SimplePublicKey(
        remoteEphemeral,
        type: KeyPairType.x25519,
      ),
    );
    ephemeral.destroy();
    final transcript = hash.sha256.convert([
      ..._canonicalBytes(helloBody),
      0,
      ..._canonicalBytes(acceptBody),
    ]).bytes;
    final salt = hash.sha256.convert([
      ..._fromB64(helloBody['nonce'] as String),
      ..._fromB64(acceptBody['nonce'] as String),
    ]).bytes;
    final expanded = await Hkdf(hmac: Hmac.sha256(), outputLength: 72)
        .deriveKey(
          secretKey: shared,
          nonce: salt,
          info: [...utf8.encode(_trustedProtocolName), ...transcript],
        );
    final bytes = List<int>.of(await expanded.extractBytes());
    if (shared is SecretKeyData) shared.destroy();
    if (expanded is SecretKeyData) expanded.destroy();

    final clientToHost = bytes.sublist(0, 32);
    final hostToClient = bytes.sublist(32, 64);
    final clientPrefix = bytes.sublist(64, 68);
    final hostPrefix = bytes.sublist(68, 72);
    _zero(bytes);
    final session = initiator
        ? SecureSession(
            sendKey: clientToHost,
            receiveKey: hostToClient,
            sendNoncePrefix: clientPrefix,
            receiveNoncePrefix: hostPrefix,
            sendDirection: 'client-to-host',
            receiveDirection: 'host-to-client',
            transcriptHash: transcript,
          )
        : SecureSession(
            sendKey: hostToClient,
            receiveKey: clientToHost,
            sendNoncePrefix: hostPrefix,
            receiveNoncePrefix: clientPrefix,
            sendDirection: 'host-to-client',
            receiveDirection: 'client-to-host',
            transcriptHash: transcript,
          );
    _zero(clientToHost);
    _zero(hostToClient);
    return session;
  }

  void _checkFresh(int timestampMs) {
    final skew = (DateTime.now().toUtc().millisecondsSinceEpoch - timestampMs)
        .abs();
    if (skew > _handshakeSkew.inMilliseconds) {
      throw const FormatException(
        'Handshake timestamp is outside the allowed window. Check both device clocks.',
      );
    }
  }

  void _rememberNonce(String nonce) {
    final now = DateTime.now().toUtc().millisecondsSinceEpoch;
    _seenNonces.removeWhere((_, expiry) => expiry < now);
    if (_seenNonces.containsKey(nonce)) {
      throw const FormatException('Handshake was replayed.');
    }
    if (_seenNonces.length >= _maxRememberedNonces) {
      throw const FormatException(
        'Too many recent handshakes; try again shortly.',
      );
    }
    _seenNonces[nonce] = now + _handshakeSkew.inMilliseconds * 2;
  }
}

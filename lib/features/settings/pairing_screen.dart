import 'dart:async';

import 'package:flutter/material.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../../app_services.dart';
import '../../security/pairing_service.dart';
import '../../security/pairing_transport_coordinator.dart';
import '../../sync/sync_transport.dart';
import '../../brand.dart';

class PairingScreen extends StatefulWidget {
  const PairingScreen({
    super.key,
    required this.pairing,
    required this.workspaceId,
    required this.lease,
    required this.onPaired,
  });

  final PairingService pairing;
  final String workspaceId;
  final TransportLease lease;

  /// Called once trust has been established, with the peer's device id and the
  /// workspace the invitation covered, so the peer can be made a member.
  final void Function(String peerDeviceId, String workspaceId) onPaired;

  @override
  State<PairingScreen> createState() => _PairingScreenState();
}

class _PairingScreenState extends State<PairingScreen>
    with SingleTickerProviderStateMixin {
  late final TabController _tabs;
  late final PairingTransportCoordinator _coordinator;

  LocalNetworkTransport? _wifi;
  BluetoothLeTransport? _bluetooth;

  final _invitationController = TextEditingController();
  final _displayNameController = TextEditingController();

  String _transportChoice = 'wifi';
  List<PairingTransportPeer> _peers = const [];
  String? _selectedPeerId;
  PairingInvitation? _hostInvitation;
  PairingChallenge? _hostChallenge;
  JoinVerification? _guestVerification;
  String? _status;
  bool _busy = false;
  bool _scannerVisible = false;
  bool _scanHandled = false;
  bool _hostApprovalRequested = false;
  bool _connected = false;
  bool _guestPaired = false;
  bool _hostPaired = false;

  SyncTransport get _selectedTransport {
    if (_transportChoice == 'ble') {
      return _bluetooth ??= BluetoothLeTransport();
    }
    return _wifi ??= LocalNetworkTransport();
  }

  @override
  void initState() {
    super.initState();
    _tabs = TabController(length: 2, vsync: this);
    _coordinator = PairingTransportCoordinator(
      pairing: widget.pairing,
      onHostChallenge: (challenge) {
        if (!mounted) return;
        setState(() {
          _hostChallenge = challenge;
          _hostApprovalRequested = false;
          _status =
              'A device has requested to join. Confirm the device name and '
              'compare the six-digit code on both devices before approving.';
        });
      },
      onHostPaired: (deviceId, displayName) {
        widget.onPaired(deviceId, widget.workspaceId);
        if (!mounted) return;
        setState(() {
          _hostPaired = true;
          // Remove the spent bearer-token QR from the visible widget state.
          _hostInvitation = null;
          _hostApprovalRequested = false;
          _status =
              '$displayName ($deviceId) completed pairing and is now trusted.';
        });
      },
    );
  }

  @override
  void dispose() {
    widget.lease.release('pairing-host');
    widget.lease.release('pairing-client');
    _tabs.dispose();
    _invitationController.dispose();
    _displayNameController.dispose();
    unawaited(_coordinator.dispose());
    super.dispose();
  }

  Future<void> _run(Future<void> Function() action) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _status = null;
    });
    try {
      await action();
    } catch (error) {
      if (mounted) {
        setState(() => _status = 'Operation failed: $error');
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _startHosting() => _run(() async {
    if (!widget.lease.tryAcquire('pairing-host')) {
      throw StateError(
        'Another pairing or sync session is using the radio. Stop it first.',
      );
    }
    final PairingInvitation invitation;
    try {
      invitation = await _coordinator.startHosting(
        transport: _selectedTransport,
        workspaceId: widget.workspaceId,
        serviceName: kAppName,
      );
    } catch (_) {
      widget.lease.release('pairing-host');
      rethrow;
    }
    setState(() {
      _hostInvitation = invitation;
      _hostChallenge = null;
      _hostApprovalRequested = false;
      _hostPaired = false;
      _status =
          'Hosting is active. The invitation expires at '
          '${invitation.expiresAt.toLocal()}. Keep the QR private.';
    });
  });

  Future<void> _stopHosting() => _run(() async {
    await _coordinator.stopHosting();
    widget.lease.release('pairing-host');
    setState(() {
      _hostInvitation = null;
      _hostChallenge = null;
      _hostApprovalRequested = false;
      _status = 'Hosting stopped.';
    });
  });

  Future<void> _discoverPeers() => _run(() async {
    final peers = await _coordinator.discoverPeers(
      _selectedTransport,
      timeout: const Duration(seconds: 8),
    );
    setState(() {
      _peers = peers;
      _selectedPeerId = null;
      _connected = false;
      _status = peers.isEmpty
          ? 'No nearby $kAppName devices were discovered. Check that '
                'both devices are on the same reachable network or advertising BLE.'
          : 'Found ${peers.length} nearby device(s). Select the intended device.';
    });
  });

  Future<void> _connectToPeer(PairingTransportPeer peer) => _run(() async {
    if (!widget.lease.tryAcquire('pairing-client')) {
      throw StateError(
        'Another pairing or sync session is using the radio. Stop it first.',
      );
    }
    try {
      await _coordinator.connect(
        transport: _selectedTransport,
        peerId: peer.id,
      );
    } catch (_) {
      widget.lease.release('pairing-client');
      rethrow;
    }
    setState(() {
      _selectedPeerId = peer.id;
      _connected = true;
      _status =
          'Connected to ${peer.name}. Discovery is not authentication; '
          'continue by verifying the QR invitation and comparison code.';
    });
  });

  Future<void> _disconnectFromHost() => _run(() async {
    await _coordinator.disconnectClient();
    widget.lease.release('pairing-client');
    setState(() {
      _connected = false;
      _guestPaired = false;
      _guestVerification = null;
      _status = 'Disconnected. The active encrypted session was closed.';
    });
  });

  Future<void> _beginJoining() => _run(() async {
    if (!_connected) {
      throw StateError('Discover and connect to the host device first.');
    }
    final code = _invitationController.text.trim();
    if (code.isEmpty) throw StateError('Scan or enter the host invitation QR.');
    final verification = await _coordinator.beginJoining(
      invitationCode: code,
      displayName: _displayNameController.text.trim().isEmpty
          ? null
          : _displayNameController.text.trim(),
    );
    setState(() {
      _guestVerification = verification;
      _guestPaired = false;
      _status =
          'The host identity and signed challenge were verified. '
          'Compare this code with the code displayed on the host device. '
          'Continue only if they match exactly.';
    });
  });

  Future<void> _confirmJoining() => _run(() async {
    final verification = _guestVerification;
    if (verification == null)
      throw StateError('Verify the host challenge first.');
    await _coordinator.confirmJoining(
      displayedCode: verification.shortAuthenticationString,
    );
    widget.onPaired(verification.hostDeviceId, verification.workspaceId);
    setState(() {
      _guestPaired = true;
      _invitationController.clear();
      _status =
          'The host approval and final receipt were verified. '
          'This device is now paired with the host.';
    });
  });

  void _approveHostChallenge() {
    final challenge = _hostChallenge;
    if (challenge == null) return;
    try {
      // This button is an explicit human assertion that the user has compared
      // the code on both physical devices and verified the displayed device name.
      _coordinator.approveOnHost(challenge.shortAuthenticationString);
      setState(() {
        _hostApprovalRequested = true;
        _status =
            'Host approval submitted. Waiting for the guest to complete '
            'the signed final receipt.';
      });
    } catch (error) {
      setState(() => _status = 'Approval failed: $error');
    }
  }

  void _onDetect(BarcodeCapture capture) {
    if (_scanHandled) return;
    for (final barcode in capture.barcodes) {
      final value = barcode.rawValue;
      if (value != null && value.isNotEmpty) {
        _scanHandled = true;
        setState(() {
          _invitationController.text = value;
          _scannerVisible = false;
          _status =
              'Invitation QR captured. Connect to the host and request pairing.';
        });
        break;
      }
    }
  }

  Widget _transportSelector() => Padding(
    padding: const EdgeInsets.all(12),
    child: SegmentedButton<String>(
      segments: const [
        ButtonSegment(
          value: 'wifi',
          icon: Icon(Icons.wifi),
          label: Text('Local Wi-Fi'),
        ),
        ButtonSegment(
          value: 'ble',
          icon: Icon(Icons.bluetooth),
          label: Text('Bluetooth LE'),
        ),
      ],
      selected: {_transportChoice},
      onSelectionChanged:
          _busy ||
              _coordinator.isHosting ||
              _connected ||
              _coordinator.hasGuestSession
          ? null
          : (values) {
              if (values.isEmpty || values.first == _transportChoice) return;
              setState(() {
                _transportChoice = values.first;
                _peers = const [];
                _selectedPeerId = null;
                _connected = false;
                _status = null;
              });
            },
    ),
  );

  Widget _hostTab() => ListView(
    padding: const EdgeInsets.fromLTRB(16, 8, 16, 20),
    children: [
      const Text(
        'Host a private pairing session. Both devices must be nearby. '
        'Local Wi-Fi uses Bonjour and TCP; Bluetooth uses a custom GATT service.',
      ),
      const SizedBox(height: 12),
      if (!_coordinator.isHosting)
        FilledButton.icon(
          onPressed: _busy ? null : _startHosting,
          icon: const Icon(Icons.qr_code_2),
          label: const Text('Start hosting and create invitation'),
        )
      else if (_hostInvitation != null) ...[
        Center(
          child: QrImageView(
            data: _hostInvitation!.code,
            size: 220,
            errorCorrectionLevel: QrErrorCorrectLevel.Q,
          ),
        ),
        SelectableText('Host device: ${_hostInvitation!.hostDeviceId}'),
        SelectableText('Workspace: ${_hostInvitation!.workspaceId}'),
        Text('Expires: ${_hostInvitation!.expiresAt.toLocal()}'),
        OutlinedButton(
          onPressed: _busy ? null : _stopHosting,
          child: const Text('Stop hosting'),
        ),
      ] else if (_coordinator.isHosting) ...[
        const Text(
          'The invitation has been consumed. Stop this session before '
          'hosting another device-pairing invitation.',
        ),
        OutlinedButton(
          onPressed: _busy ? null : _stopHosting,
          child: const Text('Stop hosting'),
        ),
      ],
      if (_hostChallenge != null) ...[
        const Divider(height: 28),
        Text(
          'Joining device: ${_hostChallenge!.joiningDisplayName}',
          style: Theme.of(context).textTheme.titleMedium,
        ),
        SelectableText('Device identity: ${_hostChallenge!.joiningDeviceId}'),
        const SizedBox(height: 8),
        Text(
          'Compare this six-digit code with the joining device:',
          style: Theme.of(context).textTheme.bodyMedium,
        ),
        Center(
          child: SelectableText(
            _hostChallenge!.shortAuthenticationString,
            style: Theme.of(context).textTheme.headlineLarge,
          ),
        ),
        const Text(
          'Do not approve unless the person on the other device confirms '
          'that both codes match and the joining device is the one intended.',
        ),
        const SizedBox(height: 8),
        FilledButton(
          onPressed: _busy || _hostApprovalRequested
              ? null
              : _approveHostChallenge,
          child: Text(
            _hostApprovalRequested
                ? 'Approval submitted'
                : 'I compared both codes — approve device',
          ),
        ),
      ],
      if (_hostPaired)
        const ListTile(
          leading: Icon(Icons.verified, color: Colors.green),
          title: Text('Device paired and trusted'),
        ),
    ],
  );

  Widget _peerList() {
    if (_peers.isEmpty) {
      return const Padding(
        padding: EdgeInsets.symmetric(vertical: 12),
        child: Text('No discovered devices yet.'),
      );
    }
    return Column(
      children: _peers.map((peer) {
        final selected = _selectedPeerId == peer.id;
        return Card(
          child: ListTile(
            leading: Icon(
              _transportChoice == 'ble' ? Icons.bluetooth : Icons.devices,
            ),
            title: Text(peer.name),
            subtitle: Text(
              _transportChoice == 'ble'
                  ? 'Bluetooth device · RSSI ${peer.rssi ?? 'unknown'}'
                  : peer.address ?? peer.id,
            ),
            trailing: selected
                ? const Icon(Icons.link, color: Colors.green)
                : const Icon(Icons.chevron_right),
            onTap: _busy ? null : () => _connectToPeer(peer),
          ),
        );
      }).toList(),
    );
  }

  Widget _joinTab() => ListView(
    padding: const EdgeInsets.fromLTRB(16, 8, 16, 20),
    children: [
      const Text(
        'Discover and connect to the host using the same transport selected above. '
        'A discovered device is not trusted until signed pairing succeeds.',
      ),
      const SizedBox(height: 8),
      OutlinedButton.icon(
        onPressed: _busy ? null : _discoverPeers,
        icon: const Icon(Icons.search),
        label: const Text('Discover nearby devices'),
      ),
      _peerList(),
      if (_connected) ...[
        ListTile(
          leading: const Icon(Icons.link),
          title: Text(
            _guestPaired ? 'Paired session active' : 'Transport connected',
          ),
          subtitle: Text(
            _guestPaired
                ? 'End-to-end encrypted session established.'
                : 'Identity authentication is still required.',
          ),
          trailing: TextButton(
            onPressed: _busy ? null : _disconnectFromHost,
            child: const Text('Disconnect'),
          ),
        ),
      ],
      const Divider(height: 28),
      OutlinedButton.icon(
        onPressed: () => setState(() {
          _scannerVisible = !_scannerVisible;
          _scanHandled = false;
        }),
        icon: const Icon(Icons.qr_code_scanner),
        label: Text(
          _scannerVisible ? 'Close QR scanner' : 'Scan host invitation QR',
        ),
      ),
      if (_scannerVisible)
        SizedBox(height: 260, child: MobileScanner(onDetect: _onDetect)),
      TextField(
        controller: _invitationController,
        minLines: 2,
        maxLines: 4,
        autocorrect: false,
        enableSuggestions: false,
        decoration: const InputDecoration(
          labelText: 'Invitation QR payload (manual fallback)',
          border: OutlineInputBorder(),
        ),
      ),
      const SizedBox(height: 8),
      TextField(
        controller: _displayNameController,
        maxLength: 64,
        decoration: const InputDecoration(
          labelText: 'Name for this device (optional)',
          border: OutlineInputBorder(),
        ),
      ),
      FilledButton(
        onPressed: _busy || !_connected ? null : _beginJoining,
        child: const Text('Verify invitation and request pairing'),
      ),
      if (_guestVerification != null) ...[
        const Divider(height: 28),
        Text(
          'Host: ${_guestVerification!.hostDisplayName}',
          style: Theme.of(context).textTheme.titleMedium,
        ),
        SelectableText('Host identity: ${_guestVerification!.hostDeviceId}'),
        const Text('Compare this code with the host device before continuing:'),
        Center(
          child: SelectableText(
            _guestVerification!.shortAuthenticationString,
            style: Theme.of(context).textTheme.headlineLarge,
          ),
        ),
        FilledButton(
          onPressed: _busy || _guestPaired ? null : _confirmJoining,
          child: Text(
            _guestPaired ? 'Device paired' : 'Codes match — confirm this host',
          ),
        ),
      ],
    ],
  );

  @override
  Widget build(BuildContext context) => Column(
    children: [
      _transportSelector(),
      Material(
        color: Theme.of(context).colorScheme.surface,
        child: TabBar(
          controller: _tabs,
          tabs: const [
            Tab(text: 'Host'),
            Tab(text: 'Join'),
          ],
        ),
      ),
      Expanded(
        child: TabBarView(
          controller: _tabs,
          children: [_hostTab(), _joinTab()],
        ),
      ),
      if (_busy) const LinearProgressIndicator(),
      if (_status != null)
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 8, 12, 12),
          child: Text(_status!),
        ),
    ],
  );
}

import 'dart:async';

import 'package:flutter/material.dart';

import '../../app_services.dart';
import '../../sync/sync_session.dart';
import '../../sync/sync_transport.dart';
import '../../widgets/app_scope.dart';

/// Manual synchronisation between devices that were already paired. Nothing
/// runs in the background: one device hosts, the other connects and syncs.
class SyncScreen extends StatefulWidget {
  const SyncScreen({super.key});
  @override
  State<SyncScreen> createState() => _SyncScreenState();
}

class _SyncScreenState extends State<SyncScreen> {
  String _transportChoice = 'wifi';
  LocalNetworkTransport? _wifi;
  BluetoothLeTransport? _ble;
  List<SyncPeer> _peers = const [];
  bool _hosting = false;
  bool _busy = false;
  final List<String> _log = [];
  AppServices? _services;

  SyncTransport get _transport => _transportChoice == 'ble'
      ? (_ble ??= BluetoothLeTransport())
      : (_wifi ??= LocalNetworkTransport());

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _services = AppScope.of(context).services;
  }

  @override
  void dispose() {
    final services = _services;
    if (_hosting && services != null) {
      unawaited(services.syncHost.stop());
      services.lease.release('sync-host');
    }
    unawaited(_wifi?.dispose());
    unawaited(_ble?.dispose());
    services?.syncHost.onPeerConnected = null;
    super.dispose();
  }

  void _note(String message) {
    if (!mounted) return;
    setState(() {
      _log.insert(0, '${TimeOfDay.now().format(context)}  $message');
      if (_log.length > 40) _log.removeLast();
    });
  }

  Future<void> _guard(Future<void> Function() action) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await action();
    } catch (error) {
      _note('Failed: $error');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _startHosting() => _guard(() async {
    final services = AppScope.of(context).services;
    if (!services.lease.tryAcquire('sync-host')) {
      throw StateError(
        'Pairing or another sync is using the radio. Stop it first.',
      );
    }
    try {
      services.syncHost.onPeerConnected = (id, name) =>
          _note('$name connected securely. Changes it sends are merged here.');
      final name = 'WC ${services.deviceName}';
      if (_transportChoice == 'ble') {
        await services.syncHost.startBluetooth(
          _transport as BluetoothLeTransport,
        );
      } else {
        await services.syncHost.startLocalNetwork(
          _transport as LocalNetworkTransport,
          serviceName: name.length > 60 ? name.substring(0, 60) : name,
        );
      }
    } catch (_) {
      services.lease.release('sync-host');
      rethrow;
    }
    setState(() => _hosting = true);
    _note('Waiting for a trusted device. Only devices you paired can connect.');
  });

  Future<void> _stopHosting() => _guard(() async {
    final services = AppScope.of(context).services;
    await services.syncHost.stop();
    services.lease.release('sync-host');
    setState(() => _hosting = false);
    _note('Stopped hosting.');
  });

  Future<void> _discover() => _guard(() async {
    final services = AppScope.of(context).services;
    _note('Looking for nearby devices…');
    final peers = await services.syncClient.discover(_transport);
    setState(() => _peers = peers);
    _note(
      peers.isEmpty ? 'No devices found.' : 'Found ${peers.length} device(s).',
    );
  });

  Future<void> _sync(SyncPeer peer) => _guard(() async {
    final services = AppScope.of(context).services;
    if (!services.lease.tryAcquire('sync-client')) {
      throw StateError(
        'Pairing or another sync is using the radio. Stop it first.',
      );
    }
    try {
      final result = await services.syncClient.sync(
        transport: _transport,
        peerAddress: peer.id,
        workspaceIds: [for (final w in services.workspaces()) w.id],
        onProgress: _note,
      );
      final s = result.summary;
      _note(
        'Synced with ${result.peerName}: sent ${s.sent}, received ${s.received}'
        '${s.attachmentsSent + s.attachmentsReceived > 0 ? ', attachments ↑${s.attachmentsSent} ↓${s.attachmentsReceived}' : ''}'
        '${s.conflicts > 0 ? ', ${s.conflicts} edit(s) to review' : ''}'
        ' (${result.workspaces} workspace${result.workspaces == 1 ? '' : 's'}).',
      );
      if (result.workspaces == 0) {
        _note('No workspace is shared with that device yet.');
      }
    } finally {
      services.lease.release('sync-client');
    }
  });

  @override
  Widget build(BuildContext context) {
    final services = AppScope.of(context).services;
    final trusted = services.trustedDevices().where((d) => d.trusted).toList();
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        const Text(
          'Sync is manual and goes directly between your devices, end-to-end '
          'encrypted. Start hosting on one device, then connect and sync from '
          'the other. Both must be paired first.',
        ),
        const SizedBox(height: 12),
        if (trusted.isEmpty)
          const Card(
            child: ListTile(
              leading: Icon(Icons.info_outline),
              title: Text('No paired devices yet'),
              subtitle: Text(
                'Use the Pair tab to approve another device first.',
              ),
            ),
          ),
        SegmentedButton<String>(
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
          onSelectionChanged: _busy || _hosting
              ? null
              : (value) => setState(() {
                  _transportChoice = value.first;
                  _peers = const [];
                }),
        ),
        const SizedBox(height: 16),
        Text('Host', style: Theme.of(context).textTheme.titleMedium),
        const SizedBox(height: 4),
        if (!_hosting)
          FilledButton.icon(
            onPressed: _busy || trusted.isEmpty ? null : _startHosting,
            icon: const Icon(Icons.wifi_tethering),
            label: const Text('Wait for a trusted device'),
          )
        else
          FilledButton.tonalIcon(
            onPressed: _busy ? null : _stopHosting,
            icon: const Icon(Icons.stop_circle_outlined),
            label: const Text('Stop hosting'),
          ),
        const SizedBox(height: 20),
        Text('Connect', style: Theme.of(context).textTheme.titleMedium),
        const SizedBox(height: 4),
        OutlinedButton.icon(
          onPressed: _busy || _hosting || trusted.isEmpty ? null : _discover,
          icon: const Icon(Icons.search),
          label: const Text('Find nearby devices'),
        ),
        for (final peer in _peers)
          ListTile(
            leading: const Icon(Icons.devices),
            title: Text(peer.name),
            trailing: FilledButton(
              onPressed: _busy ? null : () => _sync(peer),
              child: const Text('Sync now'),
            ),
          ),
        const SizedBox(height: 20),
        Text('Activity', style: Theme.of(context).textTheme.titleMedium),
        if (_busy) const LinearProgressIndicator(),
        for (final line in _log)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 2),
            child: Text(line, style: Theme.of(context).textTheme.bodySmall),
          ),
        if (_log.isEmpty) const Text('Nothing yet.'),
      ],
    );
  }
}

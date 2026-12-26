import 'package:flutter/material.dart';
import 'package:intl/intl.dart';

import '../../widgets/app_scope.dart';
import '../settings/pairing_screen.dart';
import '../sync/sync_screen.dart';

class DevicesScreen extends StatefulWidget {
  const DevicesScreen({super.key});
  @override
  State<DevicesScreen> createState() => _DevicesScreenState();
}

class _DevicesScreenState extends State<DevicesScreen> {
  int _tab = 0;

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.all(12),
          child: SegmentedButton<int>(
            segments: const [
              ButtonSegment(
                value: 0,
                icon: Icon(Icons.sync),
                label: Text('Sync'),
              ),
              ButtonSegment(
                value: 1,
                icon: Icon(Icons.qr_code_2),
                label: Text('Pair'),
              ),
              ButtonSegment(
                value: 2,
                icon: Icon(Icons.verified_user_outlined),
                label: Text('Devices'),
              ),
            ],
            selected: {_tab},
            onSelectionChanged: (value) => setState(() => _tab = value.first),
          ),
        ),
        Expanded(
          // IndexedStack keeps hosting sessions alive while switching tabs.
          child: IndexedStack(
            index: _tab,
            children: [
              const SyncScreen(),
              DataBuilder(
                builder: (context, services) => PairingScreen(
                  key: ValueKey(services.activeWorkspaceId),
                  pairing: services.pairing,
                  workspaceId: services.activeWorkspaceId,
                  lease: services.lease,
                  onPaired: (deviceId, workspaceId) => services.onPeerPaired(
                    peerDeviceId: deviceId,
                    workspaceId: workspaceId,
                  ),
                ),
              ),
              const _TrustedDevices(),
            ],
          ),
        ),
      ],
    );
  }
}

class _TrustedDevices extends StatelessWidget {
  const _TrustedDevices();

  @override
  Widget build(BuildContext context) => DataBuilder(
    builder: (context, s) {
      final devices = s.trustedDevices();
      return ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Card(
            child: ListTile(
              leading: const Icon(Icons.smartphone),
              title: Text('${s.deviceName} (this device)'),
              subtitle: Text(
                'Fingerprint ${_spaced(s.deviceId)}\n'
                'Compare this on both devices when pairing.',
              ),
              isThreeLine: true,
            ),
          ),
          const SizedBox(height: 8),
          if (devices.isEmpty) const Text('No other devices are paired.'),
          for (final device in devices)
            Card(
              child: ListTile(
                leading: Icon(
                  device.trusted ? Icons.verified_user : Icons.block,
                ),
                title: Text(device.displayName),
                subtitle: Text(
                  '${device.trusted ? 'Trusted' : 'Revoked'} · added '
                  '${DateFormat.yMMMd().format(device.addedAt)}\n'
                  'Fingerprint ${device.fingerprint}',
                ),
                isThreeLine: true,
                trailing: device.trusted
                    ? TextButton(
                        onPressed: () async {
                          final confirmed = await showDialog<bool>(
                            context: context,
                            builder: (context) => AlertDialog(
                              title: Text('Revoke ${device.displayName}?'),
                              content: const Text(
                                'It will immediately lose access to all shared '
                                'workspaces and cannot sync again unless you pair '
                                'it anew. Data it already received stays on it.',
                              ),
                              actions: [
                                TextButton(
                                  onPressed: () =>
                                      Navigator.of(context).pop(false),
                                  child: const Text('Cancel'),
                                ),
                                FilledButton(
                                  onPressed: () =>
                                      Navigator.of(context).pop(true),
                                  child: const Text('Revoke'),
                                ),
                              ],
                            ),
                          );
                          if (confirmed == true) s.revokeDevice(device.id);
                        },
                        child: const Text('Revoke'),
                      )
                    : null,
              ),
            ),
        ],
      );
    },
  );

  static String _spaced(String id) => id.length < 16
      ? id
      : id
            .substring(0, 16)
            .replaceAllMapped(RegExp(r'.{4}'), (m) => '${m[0]} ')
            .trim();
}

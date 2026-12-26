import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:intl/intl.dart';

import '../../app_controller.dart';
import '../../app_services.dart';
import 'relay_card.dart';
import '../../data/backup_service.dart';
import '../../platform/file_io.dart';
import '../../security/key_vault.dart';
import '../../widgets/app_scope.dart';
import '../../brand.dart';

class SettingsScreen extends StatelessWidget {
  const SettingsScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final controller = AppScope.of(context).controller;
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) => DataBuilder(
        builder: (context, services) => ListView(
          padding: const EdgeInsets.all(16),
          children: [
            _section(context, 'Appearance'),
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 8),
              child: SegmentedButton<ThemeMode>(
                segments: const [
                  ButtonSegment(
                    value: ThemeMode.system,
                    icon: Icon(Icons.brightness_auto),
                    label: Text('System'),
                  ),
                  ButtonSegment(
                    value: ThemeMode.light,
                    icon: Icon(Icons.light_mode),
                    label: Text('Light'),
                  ),
                  ButtonSegment(
                    value: ThemeMode.dark,
                    icon: Icon(Icons.dark_mode),
                    label: Text('Dark'),
                  ),
                ],
                selected: {controller.themeMode},
                onSelectionChanged: (value) =>
                    controller.setThemeMode(value.first),
              ),
            ),
            _section(context, 'This device'),
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: const Icon(Icons.badge_outlined),
              title: Text(services.deviceName),
              subtitle: const Text('Name shown to devices you pair with'),
              trailing: const Icon(Icons.edit_outlined),
              onTap: () async {
                final name = await _askText(
                  context,
                  'Device name',
                  initial: services.deviceName,
                );
                if (name != null) await controller.renameDevice(name);
              },
            ),
            _section(context, 'Profiles and workspaces'),
            _ProfilesCard(services: services),
            _section(context, 'Security'),
            _SecurityCard(controller: controller),
            _section(context, 'Backup'),
            _BackupCard(services: services),
            _section(context, 'Voice input'),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('Allow online speech recognition'),
              subtitle: const Text(
                'Off by default: dictation only runs on this device. When on, '
                'the OS may send audio to its speech service if no offline '
                'language pack is installed.',
              ),
              value: controller.allowOnlineSpeech,
              onChanged: controller.setAllowOnlineSpeech,
            ),
            if (AppServices.bridgeSupported) ...[
              _section(context, 'Browser extension'),
              _BridgeCard(services: services),
            ],
            _section(context, 'Relay (optional)'),
            RelayCard(services: services),
            _section(context, 'About'),
            const ListTile(
              contentPadding: EdgeInsets.zero,
              leading: Icon(Icons.info_outline),
              title: Text('$kAppName 0.3'),
              subtitle: Text(
                'Data never leaves your devices except by direct, encrypted '
                'pairing and sync. The custom sync and pairing protocols have '
                'not had an independent security review.',
              ),
            ),
          ],
        ),
      ),
    );
  }

  static Widget _section(BuildContext context, String title) => Padding(
    padding: const EdgeInsets.only(top: 20, bottom: 4),
    child: Text(title, style: Theme.of(context).textTheme.titleMedium),
  );
}

Future<String?> _askText(
  BuildContext context,
  String title, {
  String initial = '',
  bool obscure = false,
  String? helper,
}) {
  final controller = TextEditingController(text: initial);
  return showDialog<String>(
    context: context,
    builder: (context) => AlertDialog(
      title: Text(title),
      content: TextField(
        controller: controller,
        autofocus: true,
        obscureText: obscure,
        enableSuggestions: !obscure,
        autocorrect: !obscure,
        decoration: InputDecoration(helperText: helper, helperMaxLines: 3),
        onSubmitted: (value) => Navigator.of(context).pop(value),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: () => Navigator.of(context).pop(controller.text),
          child: const Text('OK'),
        ),
      ],
    ),
  );
}

void _toast(BuildContext context, String message) => ScaffoldMessenger.of(
  context,
).showSnackBar(SnackBar(content: Text(message)));

String _errorText(Object error) {
  if (error is ArgumentError)
    return error.message?.toString() ?? 'Invalid value.';
  if (error is FormatException) return error.message;
  if (error is WrongSecretException)
    return 'Incorrect passphrase or recovery key.';
  return error.toString();
}

// ---------------------------------------------------------------------------

class _ProfilesCard extends StatelessWidget {
  const _ProfilesCard({required this.services});
  final AppServices services;

  @override
  Widget build(BuildContext context) {
    final profiles = services.profiles();
    final workspaces = services.workspaces();
    return Card(
      child: Column(
        children: [
          for (final p in profiles)
            ListTile(
              leading: Icon(
                p.id == services.activeProfileId
                    ? Icons.radio_button_checked
                    : Icons.radio_button_unchecked,
              ),
              title: Text(p.displayName),
              subtitle: const Text(
                'Local profile: separate from shared workspaces',
              ),
              onTap: () => services.switchProfile(p.id),
              trailing: PopupMenuButton<String>(
                onSelected: (value) async {
                  if (value == 'rename') {
                    final name = await _askText(
                      context,
                      'Rename profile',
                      initial: p.displayName,
                    );
                    if (name != null) services.renameProfile(p.id, name);
                  } else if (value == 'delete') {
                    final ok = await showDialog<bool>(
                      context: context,
                      builder: (context) => AlertDialog(
                        title: Text('Delete "${p.displayName}"?'),
                        content: const Text(
                          'Everything in this profile\'s personal workspace is erased '
                          'from this device. This cannot be undone.',
                        ),
                        actions: [
                          TextButton(
                            onPressed: () => Navigator.of(context).pop(false),
                            child: const Text('Cancel'),
                          ),
                          FilledButton(
                            onPressed: () => Navigator.of(context).pop(true),
                            child: const Text('Delete'),
                          ),
                        ],
                      ),
                    );
                    if (ok == true &&
                        !services.deleteProfile(p.id) &&
                        context.mounted) {
                      _toast(
                        context,
                        'Switch to another profile before deleting this one.',
                      );
                    }
                  }
                },
                itemBuilder: (_) => const [
                  PopupMenuItem(value: 'rename', child: Text('Rename')),
                  PopupMenuItem(value: 'delete', child: Text('Delete…')),
                ],
              ),
            ),
          ListTile(
            leading: const Icon(Icons.person_add_alt),
            title: const Text('New profile'),
            onTap: () async {
              final name = await _askText(context, 'New profile');
              if (name != null && name.trim().isNotEmpty) {
                services.switchProfile(services.createProfile(name));
              }
            },
          ),
          const Divider(height: 1),
          for (final w in workspaces)
            ListTile(
              leading: Icon(
                w.profileId == null
                    ? Icons.group_outlined
                    : Icons.person_outline,
              ),
              title: Text(w.name),
              subtitle: Text(
                w.profileId == null ? 'Shared workspace' : 'Personal',
              ),
              selected: w.id == services.activeWorkspaceId,
              onTap: () => services.setActiveWorkspace(w.id),
              trailing: w.profileId == null
                  ? IconButton(
                      tooltip: 'Rename',
                      icon: const Icon(Icons.edit_outlined),
                      onPressed: () async {
                        final name = await _askText(
                          context,
                          'Rename workspace',
                          initial: w.name,
                        );
                        if (name != null && name.trim().isNotEmpty) {
                          services.renameWorkspace(w.id, name);
                        }
                      },
                    )
                  : null,
            ),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------

class _SecurityCard extends StatelessWidget {
  const _SecurityCard({required this.controller});
  final AppController controller;

  static const _timeouts = <(String, Duration?)>[
    ('30 seconds', Duration(seconds: 30)),
    ('1 minute', Duration(minutes: 1)),
    ('5 minutes', Duration(minutes: 5)),
    ('15 minutes', Duration(minutes: 15)),
    ('When I leave the app', null),
  ];

  Future<void> _run(
    BuildContext context,
    Future<void> Function() action,
    String done,
  ) async {
    try {
      await action();
      if (context.mounted) _toast(context, done);
    } catch (error) {
      if (context.mounted) _toast(context, _errorText(error));
    }
  }

  @override
  Widget build(BuildContext context) {
    final has = controller.hasPassphrase;
    return Card(
      child: Column(
        children: [
          const ListTile(
            leading: Icon(Icons.enhanced_encryption_outlined),
            title: Text('Database encryption'),
            subtitle: Text(
              'Always on. A random key lives in this device\'s secure storage '
              '(Keychain / Keystore). There is no account and no password reset service.',
            ),
          ),
          const Divider(height: 1),
          if (!has)
            ListTile(
              leading: const Icon(Icons.password),
              title: const Text('Set master passphrase'),
              subtitle: const Text(
                'Optional. Locks the app and encrypts the key with your passphrase '
                '(Argon2id). Without the passphrase or a recovery key, data cannot be opened.',
              ),
              onTap: () async {
                final first = await _askText(
                  context,
                  'New master passphrase',
                  obscure: true,
                  helper:
                      'At least 10 characters. Use a phrase you will remember.',
                );
                if (first == null || !context.mounted) return;
                final again = await _askText(
                  context,
                  'Repeat passphrase',
                  obscure: true,
                );
                if (!context.mounted) return;
                if (again != first) {
                  _toast(context, 'Passphrases did not match.');
                  return;
                }
                await _run(
                  context,
                  () => controller.enablePassphrase(first),
                  'Passphrase set. Create a recovery key next.',
                );
              },
            )
          else ...[
            ListTile(
              leading: const Icon(Icons.timer_outlined),
              title: const Text('Auto-lock'),
              trailing: DropdownButton<Duration?>(
                value: _timeouts.any((t) => t.$2 == controller.autoLockAfter)
                    ? controller.autoLockAfter
                    : const Duration(minutes: 1),
                onChanged: (value) => controller.setAutoLock(value),
                items: [
                  for (final t in _timeouts)
                    DropdownMenuItem(value: t.$2, child: Text(t.$1)),
                ],
              ),
            ),
            ListTile(
              leading: const Icon(Icons.lock_outline),
              title: const Text('Lock now'),
              onTap: controller.lockNow,
            ),
            ListTile(
              leading: const Icon(Icons.key),
              title: const Text('Change passphrase'),
              onTap: () async {
                final current = await _askText(
                  context,
                  'Current passphrase',
                  obscure: true,
                );
                if (current == null || !context.mounted) return;
                final next = await _askText(
                  context,
                  'New passphrase',
                  obscure: true,
                  helper: 'At least 10 characters.',
                );
                if (next == null || !context.mounted) return;
                await _run(
                  context,
                  () => controller.changePassphrase(current, next),
                  'Passphrase changed.',
                );
              },
            ),
            ListTile(
              leading: const Icon(Icons.lock_open),
              title: const Text('Remove passphrase'),
              subtitle: const Text(
                'The app will open without asking. Data stays encrypted at rest.',
              ),
              onTap: () async {
                final current = await _askText(
                  context,
                  'Current passphrase',
                  obscure: true,
                );
                if (current == null || !context.mounted) return;
                await _run(
                  context,
                  () => controller.disablePassphrase(current),
                  'Passphrase removed.',
                );
              },
            ),
          ],
          if (has)
            FutureBuilder<bool>(
              future: controller.quick.canOffer(),
              builder: (context, snapshot) => snapshot.data == true
                  ? SwitchListTile(
                      secondary: const Icon(Icons.fingerprint),
                      title: const Text('Unlock with biometrics'),
                      subtitle: const Text(
                        'A convenience: the OS fingerprint or face check releases a key kept in '
                        'this device\'s secure storage. It is weaker than the passphrase, which '
                        'always keeps working. Turned off by a key rotation.',
                      ),
                      value: controller.quickUnlockEnabled,
                      onChanged: (on) => _run(
                        context,
                        () => controller.setQuickUnlock(on),
                        on ? 'Quick unlock is on.' : 'Quick unlock is off.',
                      ),
                    )
                  : const SizedBox.shrink(),
            ),
          ListTile(
            leading: const Icon(Icons.autorenew),
            title: const Text('Rotate database key'),
            subtitle: const Text(
              'Re-encrypts the whole database under a fresh random key. Do this if you suspect the '
              'old key leaked (for example after restoring a device from a backup). Keep the app open until it finishes.',
            ),
            onTap: () async {
              final services = controller.services;
              if (services == null) return;
              String? passphrase;
              if (has) {
                passphrase = await _askText(
                  context,
                  'Master passphrase',
                  obscure: true,
                );
                if (passphrase == null || !context.mounted) return;
              }
              try {
                final newRecovery = await services.rotateDatabaseKey(
                  passphrase: passphrase,
                );
                await controller.refreshSecurityState();
                if (!context.mounted) return;
                _toast(context, 'Database key rotated.');
                if (newRecovery != null) {
                  await showDialog<void>(
                    context: context,
                    barrierDismissible: false,
                    builder: (context) => AlertDialog(
                      title: const Text('Your new recovery key'),
                      content: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Text(
                            'The old recovery key no longer works. Store this one instead; it is shown only once.',
                          ),
                          const SizedBox(height: 12),
                          SelectableText(
                            newRecovery,
                            style: const TextStyle(
                              fontFamily: 'monospace',
                              fontSize: 16,
                            ),
                          ),
                        ],
                      ),
                      actions: [
                        FilledButton(
                          onPressed: () => Navigator.of(context).pop(),
                          child: const Text('I have saved it'),
                        ),
                      ],
                    ),
                  );
                }
              } catch (error) {
                if (context.mounted) _toast(context, _errorText(error));
              }
            },
          ),
          ListTile(
            leading: const Icon(Icons.vpn_key_outlined),
            title: Text(
              has ? 'Create recovery key' : 'Create recovery key (optional)',
            ),
            subtitle: const Text(
              'A 52-character key that unlocks your data if you forget the passphrase. '
              'Creating a new one replaces the old key.',
            ),
            onTap: () async {
              try {
                final key = await controller.vault.createRecoveryKey();
                if (!context.mounted) return;
                await showDialog<void>(
                  context: context,
                  barrierDismissible: false,
                  builder: (context) => AlertDialog(
                    title: const Text('Your recovery key'),
                    content: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const Text(
                          'Write this down or store it in a password manager. It is shown '
                          'only once and cannot be recovered.',
                        ),
                        const SizedBox(height: 12),
                        SelectableText(
                          key,
                          style: const TextStyle(
                            fontFamily: 'monospace',
                            fontSize: 16,
                          ),
                        ),
                      ],
                    ),
                    actions: [
                      TextButton(
                        onPressed: () =>
                            Clipboard.setData(ClipboardData(text: key)),
                        child: const Text('Copy'),
                      ),
                      FilledButton(
                        onPressed: () => Navigator.of(context).pop(),
                        child: const Text('I have saved it'),
                      ),
                    ],
                  ),
                );
                // Clipboard may hold the key: clear it when we know we put it there.
                unawaited(Clipboard.setData(const ClipboardData(text: '')));
              } catch (error) {
                if (context.mounted) _toast(context, _errorText(error));
              }
            },
          ),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------

class _BackupCard extends StatelessWidget {
  const _BackupCard({required this.services});
  final AppServices services;

  @override
  Widget build(BuildContext context) => Card(
    child: Column(
      children: [
        ListTile(
          leading: const Icon(Icons.upload_file),
          title: const Text('Export encrypted backup'),
          subtitle: const Text(
            'All workspaces of this profile, sealed with a backup passphrase. '
            'The device identity is not included.',
          ),
          onTap: () async {
            final pass = await _askText(
              context,
              'Backup passphrase',
              obscure: true,
              helper: 'At least 10 characters. Needed to restore this file.',
            );
            if (pass == null || !context.mounted) return;
            try {
              final bytes = await services.backup.export(
                workspaceIds: [for (final w in services.workspaces()) w.id],
                passphrase: pass,
              );
              final stamp = DateFormat('yyyyMMdd-HHmm').format(DateTime.now());
              final saved = await FileIo.saveFile(
                suggestedName: 'workday-continuity-$stamp.wcbackup',
                bytes: bytes,
              );
              if (context.mounted)
                _toast(context, saved ? 'Backup saved.' : 'Cancelled.');
            } catch (error) {
              if (context.mounted) _toast(context, _errorText(error));
            }
          },
        ),
        ListTile(
          leading: const Icon(Icons.download),
          title: const Text('Restore from backup'),
          subtitle: const Text(
            'Merges into your data; newer local edits are kept.',
          ),
          onTap: () async {
            final files = await FileIo.pickFiles(multiple: false);
            if (files.isEmpty || !context.mounted) return;
            final secret = await _askText(
              context,
              'Backup passphrase or recovery key',
              obscure: true,
            );
            if (secret == null || !context.mounted) return;
            try {
              RestoreSummary summary;
              List<int>? recovery;
              try {
                recovery = RecoveryKey.parse(secret);
              } on FormatException {
                recovery = null;
              }
              summary = recovery != null
                  ? await services.backup.restore(
                      files.first.bytes,
                      recoveryKey: recovery,
                      profileId: services.activeProfileId,
                    )
                  : await services.backup.restore(
                      files.first.bytes,
                      passphrase: secret,
                      profileId: services.activeProfileId,
                    );
              if (!context.mounted) return;
              services.repo.revision.value++;
              _toast(
                context,
                'Restored ${summary.itemsAdded} new and ${summary.itemsUpdated} '
                'updated items'
                '${summary.conflicts > 0 ? ', ${summary.conflicts} to review' : ''}.',
              );
            } catch (error) {
              if (context.mounted) _toast(context, _errorText(error));
            }
          },
        ),
      ],
    ),
  );
}

// ---------------------------------------------------------------------------

class _BridgeCard extends StatefulWidget {
  const _BridgeCard({required this.services});
  final AppServices services;
  @override
  State<_BridgeCard> createState() => _BridgeCardState();
}

class _BridgeCardState extends State<_BridgeCard> {
  String? _code;
  DateTime? _expires;
  Timer? _tick;

  @override
  void dispose() {
    _tick?.cancel();
    super.dispose();
  }

  void _newCode() {
    final bridge = widget.services.bridge;
    setState(() {
      _code = bridge.createPairingCode();
      _expires = bridge.pairingCodeExpiry;
    });
    _tick?.cancel();
    _tick = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted) return;
      if (_expires != null && DateTime.now().isAfter(_expires!)) {
        _tick?.cancel();
        setState(() => _code = null);
      } else {
        setState(() {});
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final services = widget.services;
    final bridge = services.bridge;
    final clients = bridge.clients().where((c) => c.revokedAt == null).toList();
    final remaining = _expires?.difference(DateTime.now()).inSeconds ?? 0;
    return Card(
      child: Column(
        children: [
          SwitchListTile(
            title: const Text('Accept captures from browser extension'),
            subtitle: Text(
              bridge.isRunning
                  ? 'Listening on 127.0.0.1:${bridge.port} (this computer only).'
                  : 'Off. When on, the app listens on this computer only and '
                        'accepts only paired extensions.',
            ),
            value: bridge.isRunning,
            onChanged: (on) async {
              try {
                await services.setBridgeEnabled(on);
                if (!on) {
                  _tick?.cancel();
                  setState(() => _code = null);
                }
              } catch (error) {
                if (context.mounted) _toast(context, _errorText(error));
              }
              if (mounted) setState(() {});
            },
          ),
          if (bridge.isRunning) ...[
            ListTile(
              leading: const Icon(Icons.pin_outlined),
              title: _code == null
                  ? const Text('Pair an extension')
                  : SelectableText(
                      '${_code!.substring(0, 4)} ${_code!.substring(4)}',
                      style: const TextStyle(
                        fontSize: 24,
                        letterSpacing: 2,
                        fontFamily: 'monospace',
                      ),
                    ),
              subtitle: Text(
                _code == null
                    ? 'Generate a one-time code and enter it in the extension\'s options.'
                    : bridge.wrongCodeAttempts > 0
                    ? 'Expires in ${remaining < 0 ? 0 : remaining} s. '
                          '${bridge.wrongCodeAttempts} wrong ${bridge.wrongCodeAttempts == 1 ? 'code was' : 'codes were'} '
                          'tried. If that was not you, another program on this '
                          'computer may be trying to pair.'
                    : 'Expires in ${remaining < 0 ? 0 : remaining} s. Works once.',
              ),
              trailing: TextButton(
                onPressed: _newCode,
                child: Text(_code == null ? 'Generate code' : 'New code'),
              ),
            ),
            for (final client in clients)
              ListTile(
                leading: const Icon(Icons.extension_outlined),
                title: Text(client.name),
                subtitle: Text(
                  client.lastSeenAt == null
                      ? 'Paired ${DateFormat.yMMMd().format(client.createdAt)}'
                      : 'Last used ${DateFormat.yMMMd().add_Hm().format(client.lastSeenAt!.toLocal())}',
                ),
                trailing: TextButton(
                  onPressed: () {
                    bridge.revokeClient(client.id);
                    setState(() {});
                  },
                  child: const Text('Revoke'),
                ),
              ),
          ],
        ],
      ),
    );
  }
}

import 'package:flutter/material.dart';

import '../../app_services.dart';
import '../../domain/workspace_models.dart';
import '../../relay/relay_api.dart';
import '../../relay/relay_sync.dart';

/// Optional self-hosted relay: enrol this device, switch the relay on for a
/// shared workspace and sync through it by pressing a button. Nothing here
/// runs in the background.
class RelayCard extends StatefulWidget {
  const RelayCard({super.key, required this.services});
  final AppServices services;
  @override
  State<RelayCard> createState() => _RelayCardState();
}

class _RelayCardState extends State<RelayCard> {
  final _url = TextEditingController();
  final _token = TextEditingController();
  bool _busy = false;
  String? _message;

  @override
  void initState() {
    super.initState();
    _url.text = widget.services.relayUrl ?? '';
  }

  @override
  void dispose() {
    _url.dispose();
    _token.dispose();
    super.dispose();
  }

  Future<void> _run(Future<String> Function() action) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _message = null;
    });
    try {
      final text = await action();
      if (mounted) setState(() => _message = text);
    } on RelayException catch (error) {
      if (mounted) setState(() => _message = error.toString());
    } on RelayNeedsKeys catch (error) {
      if (mounted) setState(() => _message = error.toString());
    } on RelayNotMember catch (error) {
      if (mounted) setState(() => _message = error.toString());
    } catch (error) {
      if (mounted) setState(() => _message = 'Failed: $error');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  String _summary(RelaySyncResult r) {
    final parts = <String>['sent ${r.pushed}', 'received ${r.pulled}'];
    if (r.blobsUploaded + r.blobsDownloaded > 0) {
      parts.add('attachments ↑${r.blobsUploaded} ↓${r.blobsDownloaded}');
    }
    if (r.conflicts > 0) parts.add('${r.conflicts} edit(s) to review');
    var text = 'Synced via relay: ${parts.join(', ')}.';
    if (r.needKeys > 0) {
      text +=
          ' ${r.needKeys} change(s) are locked with a newer key: sync directly with a current member to receive it.';
    }
    if (r.peersNotEnrolled > 0) {
      text +=
          ' ${r.peersNotEnrolled} member(s) have not enrolled with this relay yet.';
    }
    return text;
  }

  @override
  Widget build(BuildContext context) {
    final services = widget.services;
    final shared = services
        .workspaces()
        .where((w) => w.mode == WorkspaceMode.shared)
        .toList();
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              'A relay you host yourself lets shared workspaces sync when devices are not near each other. '
              'It only stores encrypted data and never holds a key. Sync stays manual.',
            ),
            const SizedBox(height: 8),
            TextField(
              controller: _url,
              enabled: !_busy,
              keyboardType: TextInputType.url,
              decoration: const InputDecoration(
                labelText: 'Relay address',
                hintText: 'https://relay.example.com',
              ),
            ),
            if (!services.relayEnrolled) ...[
              TextField(
                controller: _token,
                enabled: !_busy,
                autocorrect: false,
                enableSuggestions: false,
                decoration: const InputDecoration(
                  labelText: 'One-time enrolment token',
                  helperText:
                      'Created on the server with: wc-relay token create',
                ),
              ),
              const SizedBox(height: 8),
              FilledButton(
                onPressed: _busy
                    ? null
                    : () => _run(() async {
                        await services.enrollRelay(_url.text, _token.text);
                        _token.clear();
                        return 'This device is enrolled with the relay.';
                      }),
                child: const Text('Enrol this device'),
              ),
            ] else ...[
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.cloud_done_outlined),
                title: const Text('Enrolled'),
                trailing: TextButton(
                  onPressed: _busy
                      ? null
                      : () {
                          services.forgetRelay();
                          setState(
                            () => _message =
                                'This device forgot the relay. Remove it on the server with: wc-relay device revoke',
                          );
                        },
                  child: const Text('Forget'),
                ),
              ),
              if (shared.isEmpty)
                const Text(
                  'Create or join a shared workspace to use the relay.',
                ),
              for (final workspace in shared)
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text(workspace.name),
                  subtitle: Text(
                    services.relayEnabledFor(workspace.id)
                        ? 'Relay on'
                        : 'Relay off. Turn it on here, or receive the key by syncing directly with a member.',
                  ),
                  trailing: services.relayEnabledFor(workspace.id)
                      ? FilledButton(
                          onPressed: _busy
                              ? null
                              : () => _run(
                                  () async => _summary(
                                    await services.syncViaRelay(workspace.id),
                                  ),
                                ),
                          child: const Text('Sync via relay'),
                        )
                      : OutlinedButton(
                          onPressed: _busy
                              ? null
                              : () => setState(
                                  () => services.enableRelayFor(workspace.id),
                                ),
                          child: const Text('Turn on'),
                        ),
                ),
            ],
            if (_busy)
              const Padding(
                padding: EdgeInsets.only(top: 8),
                child: LinearProgressIndicator(),
              ),
            if (_message != null)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(_message!),
              ),
          ],
        ),
      ),
    );
  }
}

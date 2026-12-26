import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:workday_continuity/bridge/extension_bridge.dart';
import 'package:workday_continuity/data/content_repository.dart';
import 'package:workday_continuity/domain/content_item.dart';
import 'package:workday_continuity/domain/workspace_models.dart';

import '../support/test_db.dart';

const _origin = 'chrome-extension://abcdefghijklmnop';

void main() {
  late TestDevice device;
  late ExtensionBridge bridge;
  late HttpClient http;
  const ws = 'p-bridge';

  setUp(() async {
    device = await TestDevice.create('dev-a');
    device.repo.ensureWorkspace(
      id: ws,
      name: 'Personal',
      mode: WorkspaceMode.personal,
    );
    bridge = ExtensionBridge(
      database: device.database,
      repo: device.repo,
      activeWorkspaceId: () => ws,
    );
    await bridge.start();
    http = HttpClient();
  });
  tearDown(() async {
    http.close(force: true);
    await bridge.stop();
    await device.dispose();
  });

  Future<(int, Map<String, dynamic>)> call(
    String method,
    String path, {
    Object? body,
    String? token,
    String? origin = _origin,
    String? host,
  }) async {
    final request = await http.openUrl(
      method,
      Uri.parse('http://127.0.0.1:${bridge.port}$path'),
    );
    if (origin != null) request.headers.set('Origin', origin);
    if (token != null) request.headers.set('Authorization', 'Bearer $token');
    if (host != null) request.headers.host = host;
    if (body != null) {
      request.headers.contentType = ContentType.json;
      request.write(jsonEncode(body));
    }
    final response = await request.close();
    final text = await response.transform(utf8.decoder).join();
    return (
      response.statusCode,
      text.isEmpty
          ? <String, dynamic>{}
          : jsonDecode(text) as Map<String, dynamic>,
    );
  }

  Future<String> pair() async {
    final code = bridge.createPairingCode();
    final (status, data) = await call(
      'POST',
      '/v1/pair',
      body: {'code': code, 'name': 'Test browser'},
    );
    expect(status, 200);
    return data['token'] as String;
  }

  test(
    'ping identifies the app and is open to extension origins only',
    () async {
      final (status, data) = await call('GET', '/v1/ping');
      expect(status, 200);
      expect(data['app'], 'workday-continuity');
      final (webStatus, _) = await call(
        'GET',
        '/v1/ping',
        origin: 'https://evil.example',
      );
      expect(webStatus, 403);
    },
  );

  test('a rebinding-style Host header is refused', () async {
    final (status, _) = await call('GET', '/v1/ping', host: 'evil.example');
    expect(status, 421);
  });

  test(
    'pairing needs the current one-time code and a web origin cannot pair',
    () async {
      final code = bridge.createPairingCode();
      expect(
        (await call('POST', '/v1/pair', body: {'code': '00000000'})).$1,
        403,
      );
      expect(
        (await call(
          'POST',
          '/v1/pair',
          body: {'code': code},
          origin: 'https://evil.example',
        )).$1,
        403,
      );
      await Future<void>.delayed(ExtensionBridge.pairAttemptSpacing);
      expect((await call('POST', '/v1/pair', body: {'code': code})).$1, 200);
      expect(
        (await call('POST', '/v1/pair', body: {'code': code})).$1,
        403,
        reason: 'single use',
      );
    },
  );

  test('a burst of pairing guesses cannot burn the code', () async {
    final code = bridge.createPairingCode();
    expect(
      (await call('POST', '/v1/pair', body: {'code': '00000000'})).$1,
      403,
    );
    // Immediate retries are refused without using up an attempt.
    for (var i = 0; i < 20; i++) {
      final (status, data) = await call(
        'POST',
        '/v1/pair',
        body: {'code': '00000001'},
      );
      expect(status, 429);
      expect(data['error'], 'slow_down');
    }
    expect(bridge.wrongCodeAttempts, 1);
    await Future<void>.delayed(ExtensionBridge.pairAttemptSpacing);
    expect((await call('POST', '/v1/pair', body: {'code': code})).$1, 200);
  });

  test('a code is withdrawn after ten wrong guesses', () async {
    final code = bridge.createPairingCode();
    for (var i = 0; i < ExtensionBridge.maxCodeAttempts; i++) {
      expect(
        (await call('POST', '/v1/pair', body: {'code': '0000000$i'})).$1,
        403,
      );
      await Future<void>.delayed(ExtensionBridge.pairAttemptSpacing);
    }
    expect(bridge.wrongCodeAttempts, ExtensionBridge.maxCodeAttempts);
    final (status, data) = await call('POST', '/v1/pair', body: {'code': code});
    expect(status, 429);
    expect(data['error'], 'too_many_attempts');
  }, timeout: const Timeout(Duration(seconds: 30)));

  test('failed token checks are limited; a valid token still works', () async {
    final token = await pair();
    for (var i = 0; i < ExtensionBridge.maxAuthFailuresPerMinute - 1; i++) {
      expect((await call('GET', '/v1/meta', token: 'guess$i')).$1, 401);
    }
    expect((await call('GET', '/v1/meta', token: 'one-more')).$1, 429);
    expect((await call('GET', '/v1/meta', token: 'and-another')).$1, 429);
    expect((await call('GET', '/v1/meta', token: token)).$1, 200);
  });

  test(
    'capture requires a valid token and tokens are stored only as hashes',
    () async {
      expect((await call('POST', '/v1/capture', body: {})).$1, 401);
      expect((await call('GET', '/v1/meta', token: 'guess')).$1, 401);
      final token = await pair();
      final stored = device.database.db
          .select('SELECT token_hash FROM extension_clients')
          .single['token_hash'];
      expect(stored, isNot(token));
      expect((await call('GET', '/v1/meta', token: token)).$1, 200);
    },
  );

  test(
    'captures become items, retries are idempotent, bad kinds are refused',
    () async {
      final token = await pair();
      final payload = {
        'clientId': 'c-1',
        'kind': 'bookmark',
        'title': 'Docs',
        'url': 'https://example.com/docs',
        'category': 'Knowledge/Bookmarks',
        'tags': ['research'],
      };
      final first = await call(
        'POST',
        '/v1/capture',
        body: payload,
        token: token,
      );
      final second = await call(
        'POST',
        '/v1/capture',
        body: payload,
        token: token,
      );
      expect(first.$2['duplicate'], false);
      expect(second.$2['duplicate'], true);
      expect(second.$2['id'], first.$2['id']);

      final items = device.repo.query(ItemQuery(workspaceId: ws));
      expect(items, hasLength(1));
      expect(items.single.kind, ContentKind.bookmark);
      expect(items.single.url, 'https://example.com/docs');
      expect(items.single.tags, ['research']);

      final bad = await call(
        'POST',
        '/v1/capture',
        body: {...payload, 'clientId': 'c-2', 'kind': 'document'},
        token: token,
      );
      expect(bad.$1, 400);
    },
  );

  test('batch results are reported per item', () async {
    final token = await pair();
    final (status, data) = await call(
      'POST',
      '/v1/capture/batch',
      token: token,
      body: {
        'items': [
          {'clientId': 'a', 'kind': 'note', 'title': 'ok'},
          {'clientId': 'b', 'kind': 'nope', 'title': 'bad'},
          {'kind': 'note', 'title': 'no id'},
        ],
      },
    );
    expect(status, 200);
    final results = data['results'] as List;
    expect(results.map((r) => (r as Map)['ok']), [true, false, false]);
    expect(device.repo.query(ItemQuery(workspaceId: ws)), hasLength(1));
  });

  test('a revoked client is locked out immediately', () async {
    final token = await pair();
    bridge.revokeClient(bridge.clients().single.id);
    expect((await call('GET', '/v1/meta', token: token)).$1, 401);
  });

  test('a project id from another workspace is ignored', () async {
    final token = await pair();
    final other = device.repo.ensureWorkspace(
      id: 'p-other',
      name: 'Other',
      mode: WorkspaceMode.personal,
    );
    final project = device.repo.create(
      workspaceId: other.id,
      kind: ContentKind.project,
      title: 'Secret',
    );
    await call(
      'POST',
      '/v1/capture',
      token: token,
      body: {
        'clientId': 'x',
        'kind': 'task',
        'title': 't',
        'parentId': project.id,
      },
    );
    expect(
      device.repo.query(ItemQuery(workspaceId: ws)).single.parentId,
      isNull,
    );
  });

  test(
    'auto capture parses dictated text into a dated task inside the named project',
    () async {
      final token = await pair();
      final project = device.repo.create(
        workspaceId: ws,
        kind: ContentKind.project,
        title: 'Construction',
      );
      final payload = {
        'clientId': 'v-1',
        'kind': 'auto',
        'spoken': true,
        'text':
            'Tomorrow, call the supplier about the delayed materials and add it to the construction project',
      };
      final first = await call(
        'POST',
        '/v1/capture',
        token: token,
        body: payload,
      );
      expect(first.$1, 200);
      expect(first.$2['kind'], 'task');
      expect(first.$2['dueAt'], isNotNull);
      final again = await call(
        'POST',
        '/v1/capture',
        token: token,
        body: payload,
      );
      expect(again.$2['duplicate'], true);

      final items = device.repo
          .query(ItemQuery(workspaceId: ws))
          .where((i) => i.kind == ContentKind.task)
          .toList();
      expect(items, hasLength(1));
      expect(items.single.parentId, project.id);
      expect(items.single.dueAt, isNotNull);
      expect(items.single.body, startsWith('Dictated:'));
    },
  );

  test('auto capture refuses empty or oversized text', () async {
    final token = await pair();
    expect(
      (await call(
        'POST',
        '/v1/capture',
        token: token,
        body: {'clientId': 'e', 'kind': 'auto', 'text': '  '},
      )).$1,
      400,
    );
    expect(
      (await call(
        'POST',
        '/v1/capture',
        token: token,
        body: {'clientId': 'e2', 'kind': 'auto', 'text': 'a' * 5000},
      )).$1,
      400,
    );
  });
}

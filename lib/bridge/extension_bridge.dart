import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:math';

import 'package:crypto/crypto.dart' as hash;

import '../capture/capture_parser.dart';
import '../data/content_repository.dart';
import '../data/encrypted_database.dart';
import '../domain/content_item.dart';

class ExtensionClient {
  const ExtensionClient({
    required this.id,
    required this.name,
    required this.createdAt,
    this.lastSeenAt,
    this.revokedAt,
  });
  final String id;
  final String name;
  final DateTime createdAt;
  final DateTime? lastSeenAt;
  final DateTime? revokedAt;
}

/// Local HTTP endpoint that lets the browser extension save into the app.
///
/// Threat model: only software on this computer can reach the socket (bound to
/// loopback). Web pages are kept out by (1) rejecting every request whose
/// `Origin` is not a browser-extension origin, (2) requiring a matching
/// `Host` header (blocks DNS rebinding) and (3) requiring a random bearer token
/// that is handed out only after the user types a one-time code shown in the
/// app. Tokens are stored only as SHA-256 hashes and can be revoked. Traffic is
/// plain HTTP on loopback, so other local processes of the same user could
/// observe it; the bridge is therefore off unless the user turns it on.
class ExtensionBridge {
  ExtensionBridge({
    required this.database,
    required this.repo,
    required this.activeWorkspaceId,
    this.preferredPort = defaultPort,
  });

  static const int defaultPort = 47821;
  static const int portSpan = 10;
  static const int _maxBody = 256 * 1024;

  /// Requests handled at once; more are refused with 503 so a local program
  /// cannot pile up open connections.
  static const int maxConcurrentRequests = 16;

  /// Wrong codes allowed per pairing code (10 tries out of 10^8 values).
  static const int maxCodeAttempts = 10;

  /// Pairing attempts closer together than this are refused without using up
  /// an attempt, so a code cannot be burnt in a burst.
  static const Duration pairAttemptSpacing = Duration(milliseconds: 500);

  /// Failed bearer-token checks allowed per minute before further unknown
  /// tokens are refused with 429 for the rest of that minute. Valid tokens
  /// are always accepted.
  static const int maxAuthFailuresPerMinute = 30;

  final EncryptedDatabase database;
  final ContentRepository repo;
  final String Function() activeWorkspaceId;
  final int preferredPort;

  HttpServer? _server;
  String? _code;
  DateTime? _codeExpires;
  int _codeAttempts = 0;
  DateTime? _lastPairAttempt;
  int _inFlight = 0;
  final List<DateTime> _authFailures = [];

  /// Wrong codes tried against the current (or last) pairing code. Shown in
  /// Settings so the person notices if something else is trying to pair.
  int get wrongCodeAttempts => _wrongCodes;
  int _wrongCodes = 0;
  final Random _random = Random.secure();

  bool get isRunning => _server != null;
  int? get port => _server?.port;

  Future<void> start() async {
    if (_server != null) return;
    Object? lastError;
    for (var offset = 0; offset < portSpan; offset++) {
      try {
        final server = await HttpServer.bind(
          InternetAddress.loopbackIPv4,
          preferredPort + offset,
        );
        // Slow or silent clients are dropped; a failure while answering one request
        // must never surface as an unhandled error.
        server.idleTimeout = const Duration(seconds: 15);
        server.listen(
          (request) => unawaited(_admit(request).catchError((Object _) {})),
          onError: (Object _) {},
          cancelOnError: false,
        );
        _server = server;
        return;
      } on SocketException catch (error) {
        lastError = error;
      }
    }
    throw StateError('No free local port for the browser bridge: $lastError');
  }

  Future<void> stop() async {
    _code = null;
    final server = _server;
    _server = null;
    await server?.close(force: true);
  }

  /// Eight-digit one-time code, valid for two minutes and five attempts.
  String createPairingCode() {
    final value = _random.nextInt(100000000).toString().padLeft(8, '0');
    _code = value;
    _codeExpires = DateTime.now().add(const Duration(minutes: 2));
    _codeAttempts = 0;
    _wrongCodes = 0;
    return value;
  }

  DateTime? get pairingCodeExpiry => _codeExpires;

  List<ExtensionClient> clients() => database.db
      .select(
        'SELECT id, name, created_at, last_seen_at, revoked_at '
        'FROM extension_clients ORDER BY created_at',
      )
      .map(
        (r) => ExtensionClient(
          id: r['id'] as String,
          name: r['name'] as String,
          createdAt: DateTime.parse(r['created_at'] as String),
          lastSeenAt: r['last_seen_at'] == null
              ? null
              : DateTime.parse(r['last_seen_at'] as String),
          revokedAt: r['revoked_at'] == null
              ? null
              : DateTime.parse(r['revoked_at'] as String),
        ),
      )
      .toList();

  void revokeClient(String id) => database.db.execute(
    'UPDATE extension_clients SET revoked_at = ? WHERE id = ?',
    [DateTime.now().toUtc().toIso8601String(), id],
  );

  // ---- HTTP -------------------------------------------------------------

  static bool isExtensionOrigin(String? origin) =>
      origin != null &&
      (origin.startsWith('chrome-extension://') ||
          origin.startsWith('moz-extension://') ||
          origin.startsWith('safari-web-extension://'));

  Future<void> _admit(HttpRequest request) async {
    if (_inFlight >= maxConcurrentRequests) {
      request.response.persistentConnection = false;
      return _send(request.response, 503, {'error': 'busy'});
    }
    _inFlight++;
    try {
      await _handle(request);
    } finally {
      _inFlight--;
    }
  }

  Future<void> _handle(HttpRequest request) async {
    final response = request.response;
    try {
      final server = _server;
      final host = request.headers.value('host');
      if (server == null ||
          (host != '127.0.0.1:${server.port}' &&
              host != 'localhost:${server.port}')) {
        return await _send(response, 421, {'error': 'bad_host'});
      }
      final origin = request.headers.value('origin');
      if (origin != null) {
        if (!isExtensionOrigin(origin)) {
          return await _send(response, 403, {'error': 'origin_not_allowed'});
        }
        response.headers
          ..set('Access-Control-Allow-Origin', origin)
          ..set('Vary', 'Origin')
          ..set('Access-Control-Allow-Headers', 'Authorization, Content-Type')
          ..set('Access-Control-Allow-Methods', 'GET, POST, OPTIONS')
          ..set('Access-Control-Max-Age', '600');
      }
      if (request.method == 'OPTIONS') {
        response.statusCode = 204;
        await response.close();
        return;
      }

      final path = request.uri.path;
      if (request.method == 'GET' && path == '/v1/ping') {
        return await _send(response, 200, {
          'app': 'workday-continuity',
          'v': 1,
        });
      }
      if (request.method == 'POST' && path == '/v1/pair') {
        if (!isExtensionOrigin(origin)) {
          return await _send(response, 403, {'error': 'origin_not_allowed'});
        }
        return await _pair(request, response);
      }

      final client = _authenticate(request);
      if (client == null) {
        return await _send(response, _authThrottled ? 429 : 401, {
          'error': _authThrottled ? 'too_many_attempts' : 'unauthorized',
        });
      }

      if (request.method == 'GET' && path == '/v1/meta') {
        return await _send(response, 200, _meta());
      }
      if (request.method == 'POST' && path == '/v1/capture') {
        final body = await _readJson(request);
        return await _send(response, 200, _capture(body));
      }
      if (request.method == 'POST' && path == '/v1/capture/batch') {
        final body = await _readJson(request);
        final items = body['items'];
        if (items is! List || items.length > 50) {
          return await _send(response, 400, {'error': 'invalid_batch'});
        }
        final results = <Map<String, Object?>>[];
        for (final entry in items) {
          try {
            if (entry is! Map) throw const FormatException('item');
            results.add(_capture(Map<String, Object?>.from(entry)));
          } on FormatException catch (error) {
            results.add({
              'ok': false,
              'clientId': entry is Map ? entry['clientId'] : null,
              'error': error.message,
            });
          }
        }
        return await _send(response, 200, {'ok': true, 'results': results});
      }
      return await _send(response, 404, {'error': 'not_found'});
    } on FormatException catch (error) {
      return await _send(response, 400, {
        'error': 'invalid_request',
        'detail': error.message,
      });
    } catch (_) {
      return await _send(response, 500, {'error': 'internal'});
    }
  }

  Future<void> _pair(HttpRequest request, HttpResponse response) async {
    final body = await _readJson(request);
    final code = _code;
    final expires = _codeExpires;
    if (code == null || expires == null || DateTime.now().isAfter(expires)) {
      return _send(response, 403, {'error': 'no_active_code'});
    }
    final now = DateTime.now();
    final last = _lastPairAttempt;
    if (last != null && now.difference(last) < pairAttemptSpacing) {
      return _send(response, 429, {'error': 'slow_down'});
    }
    _lastPairAttempt = now;
    _codeAttempts++;
    if (_codeAttempts > maxCodeAttempts) {
      _code = null;
      return _send(response, 429, {'error': 'too_many_attempts'});
    }
    final supplied = body['code'];
    if (supplied is! String ||
        !_constantTimeEquals(utf8.encode(supplied), utf8.encode(code))) {
      _wrongCodes++;
      return _send(response, 403, {'error': 'wrong_code'});
    }
    _code = null; // single use
    final name =
        (body['name'] is String && (body['name'] as String).trim().isNotEmpty)
        ? (body['name'] as String).trim()
        : 'Browser extension';
    final tokenBytes = List<int>.generate(32, (_) => _random.nextInt(256));
    final token = base64Url.encode(tokenBytes).replaceAll('=', '');
    final id = ContentRepository.newId();
    database.db.execute(
      'INSERT INTO extension_clients(id, name, token_hash, created_at) VALUES (?, ?, ?, ?)',
      [
        id,
        name.length > 80 ? name.substring(0, 80) : name,
        _hashToken(token),
        DateTime.now().toUtc().toIso8601String(),
      ],
    );
    return _send(response, 200, {'ok': true, 'token': token, 'clientId': id});
  }

  /// Too many failed token checks in the last minute.
  bool get _authThrottled {
    final cutoff = DateTime.now().subtract(const Duration(minutes: 1));
    _authFailures.removeWhere((t) => t.isBefore(cutoff));
    return _authFailures.length >= maxAuthFailuresPerMinute;
  }

  String? _authenticate(HttpRequest request) {
    final header = request.headers.value('authorization');
    final token = header != null && header.startsWith('Bearer ')
        ? header.substring(7).trim()
        : '';
    final rows = token.isEmpty || token.length > 200
        ? null
        : database.db.select(
            'SELECT id FROM extension_clients WHERE token_hash = ? AND revoked_at IS NULL',
            [_hashToken(token)],
          );
    if (rows == null || rows.isEmpty) {
      _authFailures.add(DateTime.now());
      return null;
    }
    final id = rows.first['id'] as String;
    database.db.execute(
      'UPDATE extension_clients SET last_seen_at = ? WHERE id = ?',
      [DateTime.now().toUtc().toIso8601String(), id],
    );
    return id;
  }

  Map<String, Object?> _meta() {
    final ws = activeWorkspaceId();
    final workspace = repo.workspace(ws);
    return {
      'ok': true,
      'workspace': workspace?.name ?? '',
      'categories': repo.categories(ws),
      'projects': [
        for (final p in repo.projects(ws))
          {'id': p.id, 'title': p.displayTitle},
      ],
    };
  }

  static const _allowedKinds = {
    'bookmark': ContentKind.bookmark,
    'note': ContentKind.note,
    'task': ContentKind.task,
    'idea': ContentKind.idea,
    'reminder': ContentKind.reminder,
  };

  Map<String, Object?> _capture(Map<String, Object?> body) {
    final clientId = body['clientId'];
    if (clientId is! String || clientId.isEmpty || clientId.length > 100) {
      throw const FormatException('clientId is required');
    }
    // Deterministic id makes retries idempotent.
    String idFor(int index) {
      final seed = index == 0 ? 'ext:$clientId' : 'ext:$clientId#$index';
      return 'x-${hash.sha256.convert(utf8.encode(seed)).toString().substring(0, 40)}';
    }

    final id = idFor(0);
    if (body['kind'] == 'auto') return _captureAuto(body, clientId, id, idFor);
    final kind = _allowedKinds[body['kind']];
    if (kind == null) throw const FormatException('unsupported kind');
    if (repo.get(id) != null) {
      return {'ok': true, 'clientId': clientId, 'id': id, 'duplicate': true};
    }
    final ws = activeWorkspaceId();
    final parent = body['parentId'];
    String? parentId;
    if (parent is String && parent.isNotEmpty) {
      final project = repo.get(parent);
      if (project != null &&
          project.workspaceId == ws &&
          project.kind == ContentKind.project) {
        parentId = parent;
      }
    }
    final category = body['category'];
    final tags = body['tags'];
    final url = body['url'];
    repo.create(
      id: id,
      workspaceId: ws,
      kind: kind,
      title: _string(body['title']),
      body: _string(body['body']),
      category: category is String && category.trim().isNotEmpty
          ? category
          : CaptureParser.defaultCategoryFor(kind),
      tags: tags is List ? tags.whereType<String>().toList() : const [],
      state: kind == ContentKind.task ? TaskState.pending : TaskState.inbox,
      url: url is String && url.isNotEmpty ? url : null,
      parentId: parentId,
    );
    return {'ok': true, 'clientId': clientId, 'id': id, 'duplicate': false};
  }

  static const int _maxAutoText = 4000;

  /// Dictated or typed free text. The same deterministic parser as the app's
  /// quick-capture box decides the kind, date, project and tags, so a sentence
  /// such as "Tomorrow, call the supplier and add it to the construction
  /// project" arrives as a dated task inside that project.
  Map<String, Object?> _captureAuto(
    Map<String, Object?> body,
    String clientId,
    String id,
    String Function(int) idFor,
  ) {
    final text = _string(body['text']).trim();
    if (text.isEmpty) throw const FormatException('text is required');
    if (text.length > _maxAutoText)
      throw const FormatException('text too long');
    if (repo.get(id) != null) {
      return {'ok': true, 'clientId': clientId, 'id': id, 'duplicate': true};
    }
    final ws = activeWorkspaceId();
    final projects = [
      for (final p in repo.projects(ws)) ProjectRef(p.id, p.displayTitle),
    ];
    final suggestion = CaptureParser.parse(text, projects: projects);
    final kind = suggestion.kind;
    final open =
        kind == ContentKind.task ||
        kind == ContentKind.reminder ||
        kind == ContentKind.grocery;
    // Voice input is kept verbatim in the body so nothing the parser dropped is lost.
    final spoken = body['spoken'] == true;
    final original = suggestion.title == text ? '' : text;
    final bodyText = spoken ? 'Dictated: $original'.trim() : original;
    final entries =
        kind == ContentKind.grocery && suggestion.groceryItems.length > 1
        ? suggestion.groceryItems.take(50).toList()
        : [suggestion.title.isEmpty ? text : suggestion.title];
    var index = 0;
    for (final entry in entries) {
      repo.create(
        id: idFor(index++),
        workspaceId: ws,
        kind: kind,
        title: entry,
        body: entries.length > 1 ? '' : bodyText,
        category: suggestion.category,
        tags: suggestion.tags,
        state: open ? TaskState.pending : TaskState.inbox,
        priority: suggestion.priority,
        dueAt: suggestion.dueAt,
        url: suggestion.url,
        parentId: suggestion.projectId,
      );
    }
    return {
      'ok': true,
      'clientId': clientId,
      'id': id,
      'duplicate': false,
      'kind': kind.name,
      'dueAt': suggestion.dueAt?.toUtc().toIso8601String(),
    };
  }

  String _string(Object? value) {
    if (value == null) return '';
    if (value is! String)
      throw const FormatException('text fields must be strings');
    return value;
  }

  Future<Map<String, Object?>> _readJson(HttpRequest request) async {
    final length = request.contentLength;
    if (length > _maxBody) throw const FormatException('body too large');
    final builder = BytesBuilder(copy: false);
    await for (final chunk in request.timeout(const Duration(seconds: 10))) {
      builder.add(chunk);
      if (builder.length > _maxBody)
        throw const FormatException('body too large');
    }
    final decoded = jsonDecode(utf8.decode(builder.takeBytes()));
    if (decoded is! Map) throw const FormatException('body must be an object');
    return Map<String, Object?>.from(decoded);
  }

  Future<void> _send(
    HttpResponse response,
    int status,
    Map<String, Object?> body,
  ) async {
    response.statusCode = status;
    response.headers
      ..contentType = ContentType.json
      ..set('Cache-Control', 'no-store')
      ..set('X-Content-Type-Options', 'nosniff');
    response.write(jsonEncode(body));
    await response.close();
  }

  static String _hashToken(String token) =>
      hash.sha256.convert(utf8.encode(token)).toString();

  static bool _constantTimeEquals(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    var difference = 0;
    for (var i = 0; i < a.length; i++) {
      difference |= a[i] ^ b[i];
    }
    return difference == 0;
  }
}

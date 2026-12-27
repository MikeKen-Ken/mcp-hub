import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mcp_hub/controllers/hub_controller.dart';
import 'package:mcp_hub/features/operation_logs/operation_logs.dart';
import 'package:mcp_hub/models/mcp_server_entry.dart';
import 'package:mcp_hub/services/hub_mcp_constants.dart';
import 'package:mcp_hub/services/hub_mcp_host.dart';
import 'package:mcp_hub/services/mcp_catalog_store.dart';
import 'package:mcp_hub/services/mcp_paths_io.dart';
import 'package:mcp_hub/webdav/webdav_config.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _TestCatalogStore extends McpCatalogStore {
  @override
  Future<List<McpServerEntry>> load() async => const [];

  @override
  Future<void> save(List<McpServerEntry> servers) async {}
}

class _TestWebDavConfigStore extends WebDavConfigStore {
  @override
  Future<WebDavConfig> load() async => WebDavConfig.empty;

  @override
  Future<void> save(WebDavConfig config) async {}
}

Future<({int status, HttpHeaders headers, String body})> _rawRequest(
  String method,
  Uri uri, {
  Map<String, String> headers = const {},
  String? body,
}) async {
  final client = HttpClient();
  try {
    final req = await client.openUrl(method, uri);
    headers.forEach(req.headers.set);
    if (body != null) {
      req.write(body);
    }
    final res = await req.close();
    final text = await utf8.decodeStream(res);
    return (status: res.statusCode, headers: res.headers, body: text);
  } finally {
    client.close(force: true);
  }
}

void main() {
  late Directory tempProfile;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    tempProfile = await Directory.systemTemp.createTemp('hub_mcp_host_test_');
  });

  tearDown(() async {
    if (await tempProfile.exists()) {
      await tempProfile.delete(recursive: true);
    }
  });

  Future<HubController> createHub() async {
    final hub = McpPaths.withProfile(
      tempProfile,
      () => HubController(
        catalogStore: _TestCatalogStore(),
        webDavConfigStore: _TestWebDavConfigStore(),
        operationLogStore: OperationLogStore(persistToFile: false),
        initiallyLoading: false,
      ),
    );
    return hub;
  }

  test('start binds real port, generates 32-byte URL-safe token, and rotates across restarts', () async {
    final hub = await createHub();
    addTearDown(hub.dispose);
    final host = hub.hubMcpHost;

    await host.start(port: 0);
    expect(host.status, HubMcpStatus.running);
    expect(host.isRunning, isTrue);
    expect(host.boundPort, greaterThan(0));
    final firstToken = host.authToken;
    expect(firstToken, isNotNull);
    expect(firstToken!.length, greaterThanOrEqualTo(43));
    expect(RegExp(r'^[A-Za-z0-9_-]+$').hasMatch(firstToken), isTrue);

    await host.stop();
    expect(host.status, HubMcpStatus.stopped);
    expect(host.isRunning, isFalse);
    expect(host.authToken, isNull);

    await host.start(port: 0);
    expect(host.status, HubMcpStatus.running);
    expect(host.isRunning, isTrue);
    expect(host.boundPort, greaterThan(0));
    expect(host.authToken, isNotNull);
    expect(host.authToken, isNot(firstToken));
  });

  test('interleaved stop cancels in-flight start without leaving server running', () async {
    final hub = await createHub();
    addTearDown(hub.dispose);
    final host = hub.hubMcpHost;

    final startFuture = host.start(port: 0);
    await host.stop();
    await startFuture;

    expect(host.status, HubMcpStatus.stopped);
    expect(host.isRunning, isFalse);
    expect(host.authToken, isNull);
  });

  test('enforces Bearer token auth, blocks all Origins, validates Host, and serves MCP over loopback', () async {
    final hub = await createHub();
    addTearDown(hub.dispose);
    final host = hub.hubMcpHost;

    await host.start(port: 0);
    final port = host.boundPort;
    final token = host.authToken!;
    final mcpUri = Uri.parse('http://127.0.0.1:$port${HubMcpConstants.path}');
    final initPayload = jsonEncode({
      'jsonrpc': '2.0',
      'id': 1,
      'method': 'initialize',
      'params': {
        'protocolVersion': '2025-03-26',
        'capabilities': <String, dynamic>{},
        'clientInfo': {'name': 'host-test', 'version': '0.1.0'},
      },
    });
    final mcpHeaders = {
      HttpHeaders.contentTypeHeader: 'application/json',
      HttpHeaders.acceptHeader: 'application/json, text/event-stream',
    };

    // 1. Missing token -> 401 with WWW-Authenticate: Bearer
    final missingAuth = await _rawRequest(
      'POST',
      mcpUri,
      headers: mcpHeaders,
      body: initPayload,
    );
    expect(missingAuth.status, HttpStatus.unauthorized);
    expect(
      missingAuth.headers.value(HttpHeaders.wwwAuthenticateHeader),
      startsWith('Bearer'),
    );

    // 2. Wrong token -> 401
    final wrongAuth = await _rawRequest(
      'POST',
      mcpUri,
      headers: {
        ...mcpHeaders,
        HttpHeaders.authorizationHeader: 'Bearer wrong-token',
      },
      body: initPayload,
    );
    expect(wrongAuth.status, HttpStatus.unauthorized);

    // 3. Any Origin header (even localhost:3000 with valid token) -> 403
    for (final origin in const [
      'http://localhost:3000',
      'http://127.0.0.1:5173',
      'https://evil.example',
      'null',
    ]) {
      final postWithOrigin = await _rawRequest(
        'POST',
        mcpUri,
        headers: {
          ...mcpHeaders,
          HttpHeaders.authorizationHeader: 'Bearer $token',
          'Origin': origin,
        },
        body: initPayload,
      );
      expect(
        postWithOrigin.status,
        HttpStatus.forbidden,
        reason: 'POST with Origin: $origin must be blocked',
      );

      final optionsWithOrigin = await _rawRequest(
        'OPTIONS',
        mcpUri,
        headers: {'Origin': origin},
      );
      expect(
        optionsWithOrigin.status,
        HttpStatus.forbidden,
        reason: 'OPTIONS with Origin: $origin must be blocked',
      );
    }

    // 4. Forged Host header -> 403
    final forgedHost = await _rawRequest(
      'POST',
      mcpUri,
      headers: {
        ...mcpHeaders,
        HttpHeaders.hostHeader: 'evil.example:$port',
        HttpHeaders.authorizationHeader: 'Bearer $token',
      },
      body: initPayload,
    );
    expect(forgedHost.status, HttpStatus.forbidden);

    // 5. Well-known protected resource metadata does not leak authToken
    final wellKnown = await _rawRequest(
      'GET',
      Uri.parse('http://127.0.0.1:$port/.well-known/oauth-protected-resource'),
    );
    expect(wellKnown.status, HttpStatus.ok);
    expect(wellKnown.body, isNot(contains(token)));

    // 6. Valid non-browser loopback request with Bearer token -> 200 OK
    final initRes = await _rawRequest(
      'POST',
      mcpUri,
      headers: {
        ...mcpHeaders,
        HttpHeaders.authorizationHeader: 'Bearer $token',
      },
      body: initPayload,
    );
    expect(initRes.status, HttpStatus.ok);
    final sessionId = initRes.headers.value('mcp-session-id');
    expect(sessionId, isNotNull);

    final notifyRes = await _rawRequest(
      'POST',
      mcpUri,
      headers: {
        ...mcpHeaders,
        HttpHeaders.authorizationHeader: 'Bearer $token',
        'mcp-session-id': sessionId!,
      },
      body: jsonEncode({
        'jsonrpc': '2.0',
        'method': 'notifications/initialized',
      }),
    );
    expect(notifyRes.status, anyOf(HttpStatus.ok, HttpStatus.accepted));

    final statusRes = await _rawRequest(
      'POST',
      mcpUri,
      headers: {
        ...mcpHeaders,
        HttpHeaders.authorizationHeader: 'Bearer $token',
        'mcp-session-id': sessionId,
      },
      body: jsonEncode({
        'jsonrpc': '2.0',
        'id': 2,
        'method': 'tools/call',
        'params': {'name': 'get_hub_status', 'arguments': <String, dynamic>{}},
      }),
    );
    expect(statusRes.status, HttpStatus.ok);
    final statusBody = jsonDecode(statusRes.body) as Map<String, dynamic>;
    final result = statusBody['result'] as Map<String, dynamic>;
    final payloadText = (result['content'] as List).first['text'] as String;
    expect(payloadText, isNot(contains(token)));
    final payload = jsonDecode(payloadText) as Map<String, dynamic>;
    expect(payload['status'], 'running');
    expect(payload['port'], port);
  });
}

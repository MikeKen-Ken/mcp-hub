import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:mcp_dart/mcp_dart.dart';

import '../common/app_locale.dart';
import '../controllers/hub_controller.dart';
import 'hub_mcp_constants.dart';
import 'hub_mcp_tools.dart';
import 'mcp_paths.dart';

enum HubMcpStatus { stopped, starting, running, error }

/// Bounded in-memory event store with per-stream FIFO and LRU stream eviction.
class BoundedInMemoryEventStore implements EventStore {
  BoundedInMemoryEventStore({
    this.maxStreams = 64,
    this.maxEventsPerStream = 200,
  }) : assert(maxStreams > 0),
       assert(maxEventsPerStream > 0);

  final int maxStreams;
  final int maxEventsPerStream;
  final LinkedHashMap<String, List<({EventId id, JsonRpcMessage message})>>
  _events = LinkedHashMap();
  int _eventCounter = 0;

  @visibleForTesting
  int get streamCount => _events.length;

  @visibleForTesting
  int eventCountFor(StreamId streamId) => _events[streamId]?.length ?? 0;

  @override
  Future<EventId> storeEvent(StreamId streamId, JsonRpcMessage message) async {
    final eventId = (++_eventCounter).toString();
    final existing = _events.remove(streamId);
    final list = existing ?? <({EventId id, JsonRpcMessage message})>[];
    list.add((id: eventId, message: message));
    while (list.length > maxEventsPerStream) {
      list.removeAt(0);
    }
    _events[streamId] = list;
    while (_events.length > maxStreams) {
      _events.remove(_events.keys.first);
    }
    return eventId;
  }

  @override
  Future<StreamId> replayEventsAfter(
    EventId lastEventId, {
    required Future<void> Function(EventId eventId, JsonRpcMessage message)
    send,
  }) async {
    String? streamId;
    var fromIndex = -1;
    for (final entry in _events.entries) {
      final idx = entry.value.indexWhere((event) => event.id == lastEventId);
      if (idx >= 0) {
        streamId = entry.key;
        fromIndex = idx;
        break;
      }
    }
    if (streamId == null) {
      throw StateError('Event ID not found: $lastEventId');
    }
    final snapshot = _events[streamId]!.sublist(fromIndex + 1);
    for (final event in snapshot) {
      await send(event.id, event.message);
    }
    return streamId;
  }
}

/// Embedded Streamable HTTP MCP for Agent Hub itself.
class HubMcpHost extends ChangeNotifier {
  HubMcpHost(this._hub);

  static const Set<String> _allowedHosts = {'127.0.0.1', 'localhost', '[::1]'};
  static const Set<String> _blockedOriginsSentinel = {
    'https://invalid.mcp-hub.local',
  };

  final HubController _hub;
  final Random _secureRandom = Random.secure();
  StreamableMcpServer? _server;
  HubMcpStatus status = HubMcpStatus.stopped;
  String? lastError;
  int boundPort = HubMcpConstants.defaultPort;
  String? _authToken;
  bool _disposed = false;
  int _startEpoch = 0;

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  bool get isSupported => McpPaths.isDesktopSupported;

  String get endpointUrl => HubMcpConstants.endpointUrl(boundPort);

  bool get isRunning => status == HubMcpStatus.running;

  String? get authToken => _authToken;

  Future<void> syncWithSettings({required bool enabled}) async {
    if (!isSupported) {
      await stop();
      return;
    }
    if (!enabled) {
      await stop();
      return;
    }
    if (isRunning) return;
    await start();
  }

  Future<void> start({int port = HubMcpConstants.defaultPort}) async {
    if (_disposed) return;
    if (!isSupported) {
      lastError = tr(
        '当前平台不支持内置 MCP（请使用 Windows、macOS 或 Linux 桌面端）',
        'Embedded MCP is not supported on this platform (use the Windows, macOS, or Linux desktop app)',
      );
      status = HubMcpStatus.error;
      _notify();
      return;
    }

    final epoch = ++_startEpoch;
    await _stopActiveServer(bumpEpoch: false, notify: false);
    if (_disposed || epoch != _startEpoch) return;

    status = HubMcpStatus.starting;
    lastError = null;
    boundPort = port;
    _authToken = null;
    _notify();

    final token = _generateAuthToken();
    final resourcePort = port > 0 ? port : HubMcpConstants.defaultPort;

    try {
      final server = StreamableMcpServer(
        serverFactory: (_) => _buildServer(),
        host: HubMcpConstants.host,
        port: port,
        path: HubMcpConstants.path,
        eventStore: BoundedInMemoryEventStore(),
        enableDnsRebindingProtection: true,
        allowedHosts: _allowedHosts,
        allowedOrigins: _blockedOriginsSentinel,
        oauthProtectedResource: OAuthProtectedResourceOptions(
          metadata: OAuthProtectedResourceMetadata(
            resource: Uri.parse(HubMcpConstants.endpointUrl(resourcePort)),
            authorizationServers: const [],
          ),
        ),
        authenticationHandler: (request) => request is HttpRequest
            ? _authenticateRequest(request)
            : const StreamableMcpAuthenticationResult.unauthorized(
                errorDescription: 'Invalid request',
              ),
        enableJsonResponse: true,
      );
      _authToken = token;
      await server.start();
      if (_disposed || epoch != _startEpoch) {
        if (_authToken == token) {
          _authToken = null;
        }
        try {
          await server.stop();
        } catch (_) {}
        return;
      }
      _server = server;
      boundPort = server.boundPort;
      status = HubMcpStatus.running;
      debugPrint('Hub MCP 已监听 $endpointUrl');
    } catch (error) {
      if (_disposed || epoch != _startEpoch) return;
      _server = null;
      _authToken = null;
      status = HubMcpStatus.error;
      lastError = error.toString();
      debugPrint('Hub MCP 启动失败：$error');
    }
    _notify();
  }

  Future<void> stop() => _stopActiveServer(bumpEpoch: true, notify: true);

  Future<void> _stopActiveServer({
    required bool bumpEpoch,
    required bool notify,
  }) async {
    if (bumpEpoch) {
      _startEpoch++;
    }
    _authToken = null;
    final server = _server;
    _server = null;
    if (server != null) {
      try {
        await server.stop();
      } catch (error) {
        debugPrint('Hub MCP 停止失败：$error');
      }
    }
    if (notify && status != HubMcpStatus.stopped) {
      status = HubMcpStatus.stopped;
      _notify();
    }
  }

  StreamableMcpAuthenticationResult _authenticateRequest(HttpRequest request) {
    final origin = request.headers.value('origin');
    if (origin != null && origin.trim().isNotEmpty) {
      return const StreamableMcpAuthenticationResult.unauthorized(
        errorDescription: 'Origin header not allowed',
      );
    }

    final expected = _authToken;
    if (expected == null || expected.isEmpty) {
      return const StreamableMcpAuthenticationResult.unauthorized(
        errorDescription: 'Authentication token unavailable',
      );
    }

    final authHeader = request.headers.value(HttpHeaders.authorizationHeader);
    if (authHeader == null) {
      return const StreamableMcpAuthenticationResult.unauthorized(
        errorDescription: 'Missing bearer token',
      );
    }

    final trimmed = authHeader.trim();
    final spaceIdx = trimmed.indexOf(' ');
    if (spaceIdx <= 0) {
      return const StreamableMcpAuthenticationResult.unauthorized(
        errorDescription: 'Invalid authorization header',
      );
    }
    final scheme = trimmed.substring(0, spaceIdx);
    final presented = trimmed.substring(spaceIdx + 1).trim();
    if (scheme.toLowerCase() != 'bearer' ||
        !_constantTimeEquals(presented, expected)) {
      return const StreamableMcpAuthenticationResult.unauthorized(
        errorDescription: 'Invalid bearer token',
      );
    }
    return const StreamableMcpAuthenticationResult.allow();
  }

  String _generateAuthToken() {
    final bytes = List<int>.generate(32, (_) => _secureRandom.nextInt(256));
    return base64UrlEncode(bytes).replaceAll('=', '');
  }

  static bool _constantTimeEquals(String a, String b) {
    final aBytes = utf8.encode(a);
    final bBytes = utf8.encode(b);
    if (aBytes.length != bBytes.length) {
      return false;
    }
    var diff = 0;
    for (var i = 0; i < aBytes.length; i++) {
      diff |= aBytes[i] ^ bBytes[i];
    }
    return diff == 0;
  }

  McpServer _buildServer() {
    final server = McpServer(
      const Implementation(
        name: HubMcpConstants.implementationName,
        version: HubMcpConstants.implementationVersion,
      ),
      options: const McpServerOptions(
        protocol: McpProtocol.stable,
        capabilities: ServerCapabilities(tools: ServerCapabilitiesTools()),
      ),
    );
    registerHubMcpTools(server, _hub);
    return server;
  }

  @override
  void dispose() {
    _disposed = true;
    _startEpoch++;
    _authToken = null;
    final server = _server;
    _server = null;
    if (server != null) {
      unawaited(server.stop());
    }
    super.dispose();
  }
}

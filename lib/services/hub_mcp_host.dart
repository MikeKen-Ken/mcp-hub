import 'dart:async';
import 'dart:collection';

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

  final HubController _hub;
  StreamableMcpServer? _server;
  HubMcpStatus status = HubMcpStatus.stopped;
  String? lastError;
  int boundPort = HubMcpConstants.defaultPort;
  bool _disposed = false;
  int _startEpoch = 0;

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  bool get isSupported => McpPaths.isDesktopSupported;

  String get endpointUrl => HubMcpConstants.endpointUrl(boundPort);

  bool get isRunning => status == HubMcpStatus.running;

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
    await stop();
    if (_disposed || epoch != _startEpoch) return;
    status = HubMcpStatus.starting;
    lastError = null;
    boundPort = port;
    _notify();

    try {
      final server = StreamableMcpServer(
        serverFactory: (_) => _buildServer(),
        host: HubMcpConstants.host,
        port: port,
        path: HubMcpConstants.path,
        eventStore: BoundedInMemoryEventStore(),
        enableDnsRebindingProtection: true,
        allowedHosts: const {'127.0.0.1', 'localhost'},
        enableJsonResponse: true,
      );
      await server.start();
      if (_disposed || epoch != _startEpoch) {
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
      status = HubMcpStatus.error;
      lastError = error.toString();
      debugPrint('Hub MCP 启动失败：$error');
    }
    _notify();
  }

  Future<void> stop() async {
    _startEpoch++;
    final server = _server;
    _server = null;
    if (server != null) {
      try {
        await server.stop();
      } catch (error) {
        debugPrint('Hub MCP 停止失败：$error');
      }
    }
    if (status != HubMcpStatus.stopped) {
      status = HubMcpStatus.stopped;
      _notify();
    }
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
    final server = _server;
    _server = null;
    if (server != null) {
      unawaited(server.stop());
    }
    super.dispose();
  }
}

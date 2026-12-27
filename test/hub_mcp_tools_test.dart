import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mcp_dart/mcp_dart.dart';
import 'package:mcp_hub/controllers/hub_controller.dart';
import 'package:mcp_hub/features/skill_sync/skill_sync.dart';
import 'package:mcp_hub/models/mcp_server_entry.dart';
import 'package:mcp_hub/models/mcp_transport.dart';
import 'package:mcp_hub/services/hub_mcp_constants.dart';
import 'package:mcp_hub/services/hub_mcp_results.dart';
import 'package:mcp_hub/services/hub_mcp_tools.dart';
import 'package:mcp_hub/services/mcp_catalog_store.dart';
import 'package:mcp_hub/services/mcp_repo_post_pull.dart';
import 'package:mcp_hub/webdav/webdav_config.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _StubHubController extends HubController {
  _StubHubController()
    : super(
        catalogStore: _NoopCatalogStore(),
        webDavConfigStore: _NoopWebDavConfigStore(),
        initiallyLoading: false,
      );

  final List<(AgentResourceKind, SkillTarget)> convertCalls = [];
  final List<({
    String name,
    McpTransport transport,
    String? repoUrl,
    bool enabled,
    bool? autoStart,
    bool cloneRepo,
    bool autoBuildDisabled,
  })> addServerCalls = [];
  int pullSkillsCalls = 0;
  int pullHooksCalls = 0;
  bool stubSetEnabledOk = true;
  bool stubUpdateAllOk = true;

  @override
  bool get lastSetEnabledOk => stubSetEnabledOk;

  @override
  bool get lastUpdateAllOk => stubUpdateAllOk;

  @override
  Future<String> addServer({
    required String name,
    required McpTransport transport,
    String? repoUrl,
    String? command,
    List<String> args = const [],
    Map<String, String> env = const {},
    String? cwd,
    String? url,
    bool enabled = true,
    bool? autoStart,
    bool cloneRepo = true,
  }) async {
    addServerCalls.add((
      name: name,
      transport: transport,
      repoUrl: repoUrl,
      enabled: enabled,
      autoStart: autoStart,
      cloneRepo: cloneRepo,
      autoBuildDisabled: McpRepoPostPull.isAutoBuildDisabled,
    ));
    return name.isNotEmpty ? name : 'generated-id';
  }

  @override
  McpServerEntry? serverById(String id) {
    for (final s in servers) {
      if (s.id == id) return s;
    }
    return null;
  }

  @override
  Future<void> setEnabled(String id, bool enabled) async {}

  @override
  Future<void> updateAllServers() async {}

  @override
  Future<SkillSyncResult> convertResourceFromCursor(
    AgentResourceKind resource, {
    SkillTarget target = SkillTarget.codex,
  }) async {
    convertCalls.add((resource, target));
    return SkillSyncResult(
      ok: true,
      target: target,
      message: 'converted ${resource.wireName} to ${target.name}',
    );
  }

  @override
  Future<SkillSyncResult> syncAllSkillsFromWebDav() async {
    pullSkillsCalls += 1;
    return const SkillSyncResult(ok: true, message: 'pulled skills');
  }

  @override
  List<McpServerEntry> get servers => const [
    McpServerEntry(
      id: 'secret-srv',
      name: 'Secret Server',
      transport: McpTransport.stdio,
      command: 'node',
      env: {'API_KEY': 'super-secret-value'},
    ),
  ];

  @override
  Future<SkillSyncResult> syncResourceToAllTargets(
    AgentResourceKind resource,
  ) async {
    if (resource == AgentResourceKind.hook) {
      pullHooksCalls += 1;
    }
    return SkillSyncResult(ok: true, message: 'pulled ${resource.wireName}');
  }
}

class _NoopCatalogStore extends McpCatalogStore {
  @override
  Future<List<McpServerEntry>> load() async => const [];

  @override
  Future<void> save(List<McpServerEntry> servers) async {}
}

class _NoopWebDavConfigStore extends WebDavConfigStore {
  @override
  Future<WebDavConfig> load() async => WebDavConfig.empty;

  @override
  Future<void> save(WebDavConfig config) async {}
}

Future<Map<String, dynamic>> _rpc(
  int port,
  String method,
  Map<String, dynamic> params, {
  String? sessionId,
  int id = 1,
}) async {
  final client = HttpClient();
  try {
    final req = await client.postUrl(
      Uri.parse('http://127.0.0.1:$port${HubMcpConstants.path}'),
    );
    req.headers.set(HttpHeaders.contentTypeHeader, 'application/json');
    req.headers.set(
      HttpHeaders.acceptHeader,
      'application/json, text/event-stream',
    );
    if (sessionId != null) {
      req.headers.set('mcp-session-id', sessionId);
    }
    req.write(
      jsonEncode({
        'jsonrpc': '2.0',
        'id': id,
        'method': method,
        'params': params,
      }),
    );
    final res = await req.close();
    final body = await utf8.decodeStream(res);
    return {
      'status': res.statusCode,
      'sessionId': res.headers.value('mcp-session-id'),
      'body': jsonDecode(body) as Map<String, dynamic>,
    };
  } finally {
    client.close(force: true);
  }
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  test('hubMCP 工具契约对齐 Antigravity 并拒绝未知 MCP ID', () async {
    final hub = _StubHubController();
    addTearDown(hub.dispose);

    final server = StreamableMcpServer(
      serverFactory: (_) {
        final mcp = McpServer(
          const Implementation(name: 'test-hub', version: '0.1.0'),
        );
        registerHubMcpTools(mcp, hub);
        return mcp;
      },
      host: HubMcpConstants.host,
      port: 0,
      path: HubMcpConstants.path,
      eventStore: InMemoryEventStore(),
      enableDnsRebindingProtection: true,
      allowedHosts: const {'127.0.0.1', 'localhost'},
      enableJsonResponse: true,
    );
    await server.start();
    addTearDown(server.stop);
    final port = server.boundPort;

    final init = await _rpc(port, 'initialize', {
      'protocolVersion': '2025-03-26',
      'capabilities': <String, dynamic>{},
      'clientInfo': {'name': 'test', 'version': '0.1.0'},
    });
    final sessionId = init['sessionId'] as String?;

    // Send initialized notification per MCP Streamable HTTP handshake.
    final notifyClient = HttpClient();
    try {
      final req = await notifyClient.postUrl(
        Uri.parse('http://127.0.0.1:$port${HubMcpConstants.path}'),
      );
      req.headers.set(HttpHeaders.contentTypeHeader, 'application/json');
      req.headers.set(
        HttpHeaders.acceptHeader,
        'application/json, text/event-stream',
      );
      if (sessionId != null) {
        req.headers.set('mcp-session-id', sessionId);
      }
      req.write(
        jsonEncode({
          'jsonrpc': '2.0',
          'method': 'notifications/initialized',
        }),
      );
      final res = await req.close();
      await res.drain<void>();
    } finally {
      notifyClient.close(force: true);
    }

    final listRes = await _rpc(
      port,
      'tools/list',
      {},
      sessionId: sessionId,
      id: 2,
    );
    final listBody = listRes['body'] as Map<String, dynamic>;
    final tools = (listBody['result'] as Map<String, dynamic>?)?['tools']
            as List<dynamic>? ??
        (throw StateError('Unexpected tools/list response: $listBody'));
    final byName = {
      for (final t in tools.cast<Map<String, dynamic>>())
        t['name'] as String: t,
    };

    expect(byName['configure_clients']!['description'], contains('Antigravity'));
    expect(byName['sync_skills']!['description'], contains('Antigravity'));
    expect(byName['sync_hooks']!['description'], contains('Antigravity'));

    Future<Map<String, dynamic>> callTool(
      String name,
      Map<String, dynamic> args,
      int id,
    ) async {
      final res = await _rpc(
        port,
        'tools/call',
        {'name': name, 'arguments': args},
        sessionId: sessionId,
        id: id,
      );
      return (res['body'] as Map<String, dynamic>)['result']
          as Map<String, dynamic>;
    }

    final missingEnable = await callTool(
      'set_enabled',
      {'id': 'non-existent', 'enabled': true},
      3,
    );
    expect(missingEnable['isError'], isTrue);

    final cursorSkill = await callTool(
      'sync_skills',
      {'target': 'cursor', 'direction': 'pull'},
      4,
    );
    final cursorPayload =
        jsonDecode((cursorSkill['content'] as List).first['text'] as String)
            as Map<String, dynamic>;
    expect(cursorPayload['ok'], isTrue);
    expect(
      hub.convertCalls,
      contains((AgentResourceKind.skill, SkillTarget.cursor)),
    );

    final agySkill = await callTool(
      'sync_skills',
      {'target': 'antigravity', 'direction': 'pull'},
      5,
    );
    final agyPayload =
        jsonDecode((agySkill['content'] as List).first['text'] as String)
            as Map<String, dynamic>;
    expect(agyPayload['ok'], isTrue);
    expect(hub.pullSkillsCalls, 1);

    final pushCursorHook = await callTool(
      'sync_hooks',
      {'target': 'cursor', 'direction': 'push'},
      6,
    );
    final pushCursorPayload =
        jsonDecode((pushCursorHook['content'] as List).first['text'] as String)
            as Map<String, dynamic>;
    expect(pushCursorPayload['ok'], isFalse);

    final agyHook = await callTool(
      'sync_hooks',
      {'target': 'antigravity', 'direction': 'pull'},
      7,
    );
    final agyHookPayload =
        jsonDecode((agyHook['content'] as List).first['text'] as String)
            as Map<String, dynamic>;
    expect(agyHookPayload['ok'], isTrue);
    expect(hub.pullHooksCalls, 1);

    final listServersRes = await callTool('list_servers', {}, 8);
    final listServersText =
        (listServersRes['content'] as List).first['text'] as String;
    expect(listServersText, isNot(contains('super-secret-value')));
    final listServersPayload =
        jsonDecode(listServersText) as Map<String, dynamic>;
    final srv = (listServersPayload['servers'] as List).single
        as Map<String, dynamic>;
    expect(srv['envKeys'], ['API_KEY']);
    expect(srv['env'], {'API_KEY': '***'});

    // P0-02: openCode skill converts locally; invalid targets/directions/transports reject cleanly.
    final openCodeSkill = await callTool(
      'sync_skills',
      {'target': 'openCode', 'direction': 'pull'},
      9,
    );
    expect(openCodeSkill['isError'], isNot(isTrue));
    expect(
      hub.convertCalls,
      contains((AgentResourceKind.skill, SkillTarget.openCode)),
    );
    expect(hub.pullSkillsCalls, 1);

    final deletedTargetSkill = await callTool(
      'sync_skills',
      {'target': 'deepseek', 'direction': 'push'},
      10,
    );
    expect(deletedTargetSkill['isError'], isTrue);
    expect(hub.pullSkillsCalls, 1);

    final badDirectionSkill = await callTool(
      'sync_skills',
      {'target': 'antigravity', 'direction': 'invalid'},
      11,
    );
    expect(badDirectionSkill['isError'], isTrue);
    expect(hub.pullSkillsCalls, 1);

    final openCodeHook = await callTool(
      'sync_hooks',
      {'target': 'openCode', 'direction': 'pull'},
      12,
    );
    expect(openCodeHook['isError'], isTrue);
    expect(hub.pullHooksCalls, 1);

    final badTransport = await callTool(
      'add_server',
      {'name': 'bad', 'transport': 'ws', 'url': 'ws://localhost'},
      13,
    );
    expect(badTransport['isError'], isTrue);

    hub.stubSetEnabledOk = false;
    final failEnable = await callTool(
      'set_enabled',
      {'id': 'secret-srv', 'enabled': true},
      14,
    );
    final failEnablePayload =
        jsonDecode((failEnable['content'] as List).first['text'] as String)
            as Map<String, dynamic>;
    expect(failEnablePayload['ok'], isFalse);

    hub.stubUpdateAllOk = false;
    final failUpdateAll = await callTool('update_all_servers', {}, 15);
    final failUpdateAllPayload =
        jsonDecode((failUpdateAll['content'] as List).first['text'] as String)
            as Map<String, dynamic>;
    expect(failUpdateAllPayload['ok'], isFalse);

    final invalidBoolRaw = await _rpc(
      port,
      'tools/call',
      {
        'name': 'set_enabled',
        'arguments': {'id': 'secret-srv', 'enabled': 'invalid'},
      },
      sessionId: sessionId,
      id: 16,
    );
    final invalidBoolBody = invalidBoolRaw['body'] as Map<String, dynamic>;
    final invalidBoolRejected =
        invalidBoolBody['error'] != null ||
        (invalidBoolBody['result'] as Map<String, dynamic>?)?['isError'] ==
            true;
    expect(invalidBoolRejected, isTrue);
    expect(mcpStrictBool('invalid'), isNull);
    expect(mcpStrictBool('true'), isTrue);
    expect(mcpStrictBool('0'), isFalse);

    final missingRemove = await callTool(
      'remove_server',
      {'id': 'no-such-server'},
      17,
    );
    expect(missingRemove['isError'], isTrue);

    final mergeCursorSkill = await callTool(
      'sync_skills',
      {'target': 'cursor', 'direction': 'merge'},
      18,
    );
    expect(mergeCursorSkill['isError'], isTrue);

    // Reject unsafe repoUrl schemes before touching HubController.addServer.
    final beforeAddCalls = hub.addServerCalls.length;
    for (final badRepo in const [
      'file:///tmp/evil-repo',
      'http://example.com/repo.git',
      'ext::sh -c id',
      'fd::4',
      '--upload-pack=evil',
      'https://github.com/org/repo\n--evil',
    ]) {
      final res = await callTool(
        'add_server',
        {'name': 'bad-repo', 'repoUrl': badRepo},
        20,
      );
      expect(res['isError'], isTrue, reason: 'repoUrl "$badRepo" must fail');
    }
    expect(hub.addServerCalls.length, beforeAddCalls);

    // Reject duplicate server ID and reserved hubMCP before clone/addServer.
    final dupRes = await callTool(
      'add_server',
      {
        'name': 'secret-srv',
        'repoUrl': 'https://github.com/org/secret-srv.git',
      },
      21,
    );
    expect(dupRes['isError'], isTrue);

    final reservedRes = await callTool(
      'add_server',
      {
        'name': 'hubMCP',
        'repoUrl': 'https://github.com/org/hubMCP.git',
      },
      22,
    );
    expect(reservedRes['isError'], isTrue);
    expect(hub.addServerCalls.length, beforeAddCalls);

    // Valid add_server forces enabled=false, autoStart=false, and withoutAutoBuild.
    final safeAdd = await callTool(
      'add_server',
      {
        'name': 'safe-demo',
        'repoUrl': 'https://github.com/org/safe-demo.git',
        'command': 'node',
        'args': ['index.js'],
        'enabled': true,
        'autoStart': true,
      },
      23,
    );
    expect(safeAdd['isError'], isNot(isTrue));
    final safePayload =
        jsonDecode((safeAdd['content'] as List).first['text'] as String)
            as Map<String, dynamic>;
    expect(safePayload['ok'], isTrue);
    expect(safePayload['enabled'], isFalse);
    expect(safePayload['autoStart'], isFalse);
    expect(hub.addServerCalls, hasLength(beforeAddCalls + 1));
    final recorded = hub.addServerCalls.last;
    expect(recorded.enabled, isFalse);
    expect(recorded.autoStart, isFalse);
    expect(recorded.autoBuildDisabled, isTrue);
  });

  group('RepoUrlValidator & McpRepoPostPull.withoutAutoBuild', () {
    test('allows https, ssh, and SCP git@host:path and rejects unsafe schemes', () {
      expect(
        RepoUrlValidator.isValid('https://github.com/org/repo.git'),
        isTrue,
      );
      expect(
        RepoUrlValidator.isValid('ssh://git@github.com/org/repo.git'),
        isTrue,
      );
      expect(
        RepoUrlValidator.isValid('git@github.com:org/repo.git'),
        isTrue,
      );

      for (final bad in const [
        null,
        '',
        '   ',
        '-evil',
        '--upload-pack=sh',
        'file:///C:/repo',
        'http://github.com/org/repo.git',
        'ext::sh -c id',
        'fd::3',
        'https://github.com',
        'https://github.com/org/repo name',
        'https://github.com/org/repo\x00',
        'git@github.com:-evil',
      ]) {
        expect(
          RepoUrlValidator.isValid(bad),
          isFalse,
          reason: 'Expected invalid repoUrl: $bad',
        );
      }
    });

    test('withoutAutoBuild suppresses post-pull npm/uv execution in Zone', () async {
      final tempDir = await Directory.systemTemp.createTemp('no_autobuild_');
      addTearDown(() async {
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });
      // Non-executable / failing build script would fail if actually invoked.
      await File('${tempDir.path}/package.json').writeAsString(
        jsonEncode({
          'name': 'demo',
          'scripts': {'build': 'node -e "process.exit(1)"'},
        }),
      );
      await File('${tempDir.path}/pyproject.toml').writeAsString('[project]\nname="demo"\n');

      expect(McpRepoPostPull.isAutoBuildDisabled, isFalse);
      final result = await McpRepoPostPull.withoutAutoBuild(() async {
        expect(McpRepoPostPull.isAutoBuildDisabled, isTrue);
        return McpRepoPostPull.apply(localPath: tempDir.path);
      });
      expect(McpRepoPostPull.isAutoBuildDisabled, isFalse);
      expect(result.ok, isTrue);
      expect(result.message, isEmpty);
    });
  });
}

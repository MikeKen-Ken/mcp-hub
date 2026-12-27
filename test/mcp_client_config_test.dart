import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mcp_hub/common/agent_platforms.dart';
import 'package:mcp_hub/features/skill_sync/convert/hook_target_filter.dart';
import 'package:mcp_hub/models/mcp_server_entry.dart';
import 'package:mcp_hub/models/mcp_transport.dart';
import 'package:mcp_hub/services/codex_mcp_toml_rewriter.dart';
import 'package:mcp_hub/services/mcp_client_config.dart';
import 'package:mcp_hub/services/mcp_client_config_reader.dart';
import 'package:mcp_hub/services/mcp_client_configurator.dart';
import 'package:mcp_hub/services/mcp_paths_io.dart';

void main() {
  final httpServer = McpServerEntry(
    id: 'kanbanMCP',
    name: 'Kanban',
    transport: McpTransport.http,
    url: 'http://127.0.0.1:18765/mcp',
    enabled: true,
  );

  final stdioServer = McpServerEntry(
    id: 'filesystem',
    name: 'Filesystem',
    transport: McpTransport.stdio,
    command: 'npx',
    args: const ['-y', '@modelcontextprotocol/server-filesystem', '.'],
    env: const {'FOO': 'bar'},
    cwd: r'C:\work\project',
    enabled: true,
  );

  group('upsertCursorJson', () {
    test('writes http and stdio entries and keeps others', () {
      const existing = '''
{
  "mcpServers": {
    "unityMCP": {
      "url": "http://127.0.0.1:8080/mcp"
    }
  }
}
''';
      final text = McpClientConfig.upsertCursorJson(
        existing,
        servers: [httpServer, stdioServer],
        managedIds: {'kanbanMCP', 'filesystem'},
      );
      final json = jsonDecode(text) as Map<String, dynamic>;
      final servers = json['mcpServers'] as Map;
      expect(servers['unityMCP'], isNotNull);
      expect((servers['kanbanMCP'] as Map)['url'], httpServer.url);
      expect((servers['filesystem'] as Map)['command'], 'npx');
      expect((servers['filesystem'] as Map)['cwd'], r'C:\work\project');
      expect((servers['filesystem'] as Map)['env'], {'FOO': 'bar'});
      expect(
        McpClientConfig.isCursorServerConfigured(text, server: httpServer),
        isTrue,
      );
      expect(
        McpClientConfig.isCursorServerConfigured(text, server: stdioServer),
        isTrue,
      );
    });

    test('removes tombstoned servers while keeping unrelated entries', () {
      const existing = '''
{
  "mcpServers": {
    "removed": { "command": "echo" },
    "unityMCP": {
      "url": "http://127.0.0.1:8080/mcp"
    },
    "kanbanMCP": {
      "url": "http://127.0.0.1:1/mcp",
      "type": "http"
    }
  }
}
''';
      final text = McpClientConfig.upsertCursorJson(
        existing,
        servers: [httpServer],
        managedIds: {'kanbanMCP'},
        removeIds: {'removed'},
      );
      final servers = (jsonDecode(text) as Map)['mcpServers'] as Map;
      expect(servers.containsKey('removed'), isFalse);
      expect(servers['unityMCP'], isNotNull);
      expect((servers['kanbanMCP'] as Map)['url'], httpServer.url);
    });

    test('deduplicates case-variant server IDs in Cursor JSON', () {
      const existing = '''
{
  "mcpServers": {
    "unitymcp": { "url": "http://127.0.0.1:8080/mcp", "type": "http" },
    "other": { "command": "echo" }
  }
}
''';
      final unity = httpServer.copyWith(id: 'unityMCP');
      final text = McpClientConfig.upsertCursorJson(
        existing,
        servers: [unity],
        managedIds: {'unityMCP'},
      );
      final servers = (jsonDecode(text) as Map)['mcpServers'] as Map;
      expect(servers.containsKey('unitymcp'), isFalse);
      expect(servers['unityMCP'], isNotNull);
      expect(servers['other'], isNotNull);
    });

    test('omits disabled managed servers from Cursor', () {
      final disabled = httpServer.copyWith(enabled: false);
      const existing = '''
{
  "mcpServers": {
    "kanbanMCP": { "url": "http://127.0.0.1:1/mcp", "type": "http" },
    "other": { "command": "echo" }
  }
}
''';
      final text = McpClientConfig.upsertCursorJson(
        existing,
        servers: [disabled],
        managedIds: {'kanbanMCP'},
      );
      final servers = (jsonDecode(text) as Map)['mcpServers'] as Map;
      expect(servers.containsKey('kanbanMCP'), isFalse);
      expect(servers['other'], isNotNull);
    });
  });

  group('upsertCodexToml', () {
    test('writes blocks without deprecated rmcp_client and strips legacy flag', () {
      const existing = '''
[features]
rmcp_client = true
hooks = true
''';
      final text = McpClientConfig.upsertCodexToml(
        existing,
        servers: [httpServer, stdioServer],
        managedIds: {'kanbanMCP', 'filesystem'},
      );
      expect(text, contains('[mcp_servers.kanbanMCP]'));
      expect(text, contains('enabled = true'));
      expect(text, contains('url = "${httpServer.url}"'));
      expect(text, contains('[mcp_servers.filesystem]'));
      expect(text, contains('command = "npx"'));
      expect(text, contains(r'cwd = "C:\\work\\project"'));
      expect(text, contains('[mcp_servers.filesystem.env]'));
      expect(text, contains('FOO = "bar"'));
      expect(text, isNot(contains('rmcp_client')));
      expect(text, contains('hooks = true'));
      expect(
        McpClientConfig.isCodexServerConfigured(text, server: stdioServer),
        isTrue,
      );
      expect(
        McpClientConfig.isCodexServerConfigured(text, server: httpServer),
        isTrue,
      );
    });

    test('quotes server IDs containing dots in Codex TOML', () {
      final dotted = httpServer.copyWith(id: 'my.mcp.server');
      final text = McpClientConfig.upsertCodexToml(
        null,
        servers: [dotted],
        managedIds: {'my.mcp.server'},
      );
      expect(text, contains('[mcp_servers."my.mcp.server"]'));
      expect(
        McpClientConfig.isCodexServerConfigured(text, server: dotted),
        isTrue,
      );
      final parsed = McpClientConfigReader.parseCodexServers(text);
      expect(parsed.single.id, 'my.mcp.server');
    });

    test('removes tombstoned tables', () {
      final existing = '''
[mcp_servers.removed]
command = "echo"

[mcp_servers.kanbanMCP]
url = "http://127.0.0.1:1/mcp"
''';
      final text = McpClientConfig.upsertCodexToml(
        existing,
        servers: [httpServer],
        managedIds: {'kanbanMCP'},
        removeIds: {'removed'},
      );
      expect(text, isNot(contains('[mcp_servers.removed]')));
      expect(text, contains('[mcp_servers.kanbanMCP]'));
      expect(text, contains('url = "${httpServer.url}"'));
    });

    test('preserves Codex tool tables when rewriting parent', () {
      const existing = '''
[mcp_servers.kanbanMCP]
enabled = true
url = "http://127.0.0.1:1/mcp"

[mcp_servers.kanbanMCP.tools.list_projects]
approval_mode = "approve"

[mcp_servers.unityMCP]
url = "http://127.0.0.1:8080/mcp"
''';
      final text = McpClientConfig.upsertCodexToml(
        existing,
        servers: [httpServer],
        managedIds: {'kanbanMCP'},
      );
      expect(text, contains('[mcp_servers.kanbanMCP]'));
      expect(text, contains('url = "${httpServer.url}"'));
      expect(text, contains('[mcp_servers.kanbanMCP.tools.list_projects]'));
      expect(text, contains('approval_mode = "approve"'));
      expect(text, contains('[mcp_servers.unityMCP]'));
    });

    test('drops tool tables when server is tombstoned', () {
      const existing = '''
[mcp_servers.removed]
command = "echo"

[mcp_servers.removed.tools.list_board]
approval_mode = "approve"
''';
      final text = McpClientConfig.upsertCodexToml(
        existing,
        servers: [httpServer],
        managedIds: {'kanbanMCP'},
        removeIds: {'removed'},
      );
      expect(text, isNot(contains('[mcp_servers.removed]')));
      expect(text, isNot(contains('list_board')));
      expect(text, contains('[mcp_servers.kanbanMCP]'));
    });

    test('migrates case-variant orphan tool tables onto Hub id', () {
      const existing = '''
[features]
rmcp_client = true

[mcp_servers.kanbanMCP.tools.list_projects]
approval_mode = "approve"

[mcp_servers.kanbanmcp]
enabled = true
url = "http://127.0.0.1:1/mcp"
''';
      final lowercase = httpServer.copyWith(id: 'kanbanmcp');
      final text = McpClientConfig.upsertCodexToml(
        existing,
        servers: [lowercase],
        managedIds: {'kanbanmcp'},
      );
      expect(text, contains('[mcp_servers.kanbanmcp]'));
      expect(text, contains('url = "${httpServer.url}"'));
      expect(text, contains('[mcp_servers.kanbanmcp.tools.list_projects]'));
      expect(text, isNot(contains('[mcp_servers.kanbanMCP.tools.list_projects]')));
    });
  });

  group('diagnoseCursorServer', () {
    test('reports missing server', () {
      const existing = '{"mcpServers": {}}';
      final d = McpClientConfig.diagnoseCursorServer(
        existing,
        server: httpServer,
      );
      expect(d.missing, isTrue);
      expect(d.isAligned, isFalse);
    });

    test('reports field mismatches for stdio', () {
      const existing = '''
{
  "mcpServers": {
    "filesystem": {
      "command": "node",
      "args": ["wrong"],
      "cwd": "D:\\\\other",
      "env": { "FOO": "baz" }
    }
  }
}
''';
      final d = McpClientConfig.diagnoseCursorServer(
        existing,
        server: stdioServer,
      );
      expect(d.missing, isFalse);
      expect(d.diffs.map((e) => e.field), containsAll(['command', 'args', 'cwd', 'env']));
    });

    test('reports url mismatch for http', () {
      const existing = '''
{
  "mcpServers": {
    "kanbanMCP": { "url": "http://127.0.0.1:1/mcp", "type": "http" }
  }
}
''';
      final d = McpClientConfig.diagnoseCursorServer(
        existing,
        server: httpServer,
      );
      expect(d.missing, isFalse);
      expect(d.diffs.single.field, 'url');
    });

    test('treats absent Cursor entry as aligned when Hub disabled', () {
      final disabled = httpServer.copyWith(enabled: false);
      final d = McpClientConfig.diagnoseCursorServer(
        '{"mcpServers": {}}',
        server: disabled,
      );
      expect(d.isAligned, isTrue);
    });

    test('reports leftover Cursor entry when Hub disabled', () {
      final disabled = httpServer.copyWith(enabled: false);
      const existing = '''
{
  "mcpServers": {
    "kanbanMCP": { "url": "http://127.0.0.1:18765/mcp", "type": "http" }
  }
}
''';
      final d = McpClientConfig.diagnoseCursorServer(
        existing,
        server: disabled,
      );
      expect(d.isAligned, isFalse);
      expect(d.diffs.single.field, 'enabled');
    });
  });

  group('diagnoseCodexServer', () {
    test('reports missing server without matching env table', () {
      const existing = '''
[mcp_servers.filesystem.env]
FOO = "bar"
''';
      final d = McpClientConfig.diagnoseCodexServer(
        existing,
        server: stdioServer,
      );
      expect(d.missing, isTrue);
    });

    test('reports command mismatch and keeps env parse', () {
      final existing = '''
[mcp_servers.filesystem]
command = "node"
args = ["-y", "@modelcontextprotocol/server-filesystem", "."]
cwd = "C:\\\\work\\\\project"

[mcp_servers.filesystem.env]
FOO = "bar"
''';
      final d = McpClientConfig.diagnoseCodexServer(
        existing,
        server: stdioServer,
      );
      expect(d.missing, isFalse);
      expect(d.diffs.single.field, 'command');
      expect(d.diffs.single.actual, 'node');
    });

    test('writes and diagnoses Codex enabled flag', () {
      final disabled = httpServer.copyWith(enabled: false);
      final text = McpClientConfig.upsertCodexToml(
        null,
        servers: [disabled],
        managedIds: {'kanbanMCP'},
      );
      expect(text, contains('enabled = false'));
      expect(
        McpClientConfig.diagnoseCodexServer(text, server: disabled).isAligned,
        isTrue,
      );
      expect(
        McpClientConfig.diagnoseCodexServer(text, server: httpServer)
            .diffs
            .map((e) => e.field),
        contains('enabled'),
      );
    });

    test('does not require removed rmcp_client flag in diagnoseAll', () async {
      // Legacy helper remains for compatibility checks.
      expect(McpClientConfig.hasCodexRmcpClient('[mcp_servers.x]\ncommand = "a"\n'), isFalse);
      expect(
        McpClientConfig.hasCodexRmcpClient('[features]\nrmcp_client = true\n'),
        isTrue,
      );
    });
  });

  group('upsertOpenCodeJson', () {
    test('writes local and remote entries under mcp.servers (v2 schema)', () {
      const existing = '''
{
  // OpenCode JSONC comment
  "mcp": {
    "servers": {
      "legacy": {
        "type": "local",
        "command": ["echo", "keep"],
      },
    },
  },
}
''';
      final text = McpClientConfig.upsertOpenCodeJson(
        existing,
        servers: [httpServer, stdioServer],
        managedIds: {'kanbanMCP', 'filesystem'},
      );
      final json = jsonDecode(text) as Map<String, dynamic>;
      final mcp = json['mcp'] as Map<String, dynamic>;
      final servers = mcp['servers'] as Map<String, dynamic>;
      expect(mcp.containsKey('kanbanMCP'), isFalse);
      expect(servers['legacy'], isNotNull);
      final kanban = servers['kanbanMCP'] as Map;
      expect(kanban['url'], httpServer.url);
      expect(kanban['type'], 'remote');
      expect(kanban.containsKey('enabled'), isFalse);
      expect(kanban.containsKey('disabled'), isFalse);
      final fs = servers['filesystem'] as Map;
      expect(fs['type'], 'local');
      expect(fs['command'], ['npx', '-y', '@modelcontextprotocol/server-filesystem', '.']);
      expect(fs['cwd'], r'C:\work\project');
      expect(fs.containsKey('enabled'), isFalse);
      expect((fs['environment'] as Map)['FOO'], 'bar');
    });

    test('migrates deprecated flat mcp.<id> into mcp.servers.<id> and normalizes enabled', () {
      const existing = '''
{
  "mcp": {
    "legacy": {
      "type": "local",
      "command": ["echo", "keep"],
      "enabled": false
    }
  }
}
''';
      final text = McpClientConfig.upsertOpenCodeJson(
        existing,
        servers: [httpServer],
        managedIds: {'kanbanMCP'},
      );
      final json = jsonDecode(text) as Map<String, dynamic>;
      final mcp = json['mcp'] as Map<String, dynamic>;
      expect(mcp.containsKey('legacy'), isFalse);
      final servers = mcp['servers'] as Map<String, dynamic>;
      final legacy = servers['legacy'] as Map<String, dynamic>;
      expect(legacy.containsKey('enabled'), isFalse);
      expect(legacy['disabled'], isTrue);
      expect((servers['kanbanMCP'] as Map)['type'], 'remote');
    });

    test('deduplicates unmanaged case-variant legacy flat keys during migration', () {
      const existing = '''
{
  "mcp": {
    "unityMCP": {
      "type": "remote",
      "url": "http://127.0.0.1:8080/mcp"
    },
    "unitymcp": {
      "type": "remote",
      "url": "http://127.0.0.1:9090/mcp"
    },
    "kanbanmcp": {
      "type": "remote",
      "url": "http://127.0.0.1:18765/mcp"
    }
  }
}
''';
      final text = McpClientConfig.upsertOpenCodeJson(
        existing,
        servers: [httpServer],
        managedIds: {'kanbanMCP'},
      );
      final json = jsonDecode(text) as Map<String, dynamic>;
      final mcp = json['mcp'] as Map<String, dynamic>;
      final servers = mcp['servers'] as Map<String, dynamic>;
      expect(mcp.containsKey('unityMCP'), isFalse);
      expect(mcp.containsKey('unitymcp'), isFalse);
      expect(mcp.containsKey('kanbanmcp'), isFalse);
      expect(servers.keys.where((k) => k.toLowerCase() == 'unitymcp'), hasLength(1));
      expect(servers.keys.where((k) => k.toLowerCase() == 'kanbanmcp'), hasLength(1));
      expect((servers['unityMCP'] as Map)['url'], 'http://127.0.0.1:8080/mcp');
    });

    test('converts whole-value env placeholders to OpenCode {env:NAME}', () {
      final server = McpServerEntry(
        id: 'tavily',
        name: 'Tavily',
        transport: McpTransport.stdio,
        command: 'npx',
        args: const ['-y', 'mcp-remote'],
        env: const {'TAVILY_API_KEY': r'${env:TAVILY_API_KEY}'},
        enabled: true,
      );
      final text = McpClientConfig.upsertOpenCodeJson(
        null,
        servers: [server],
        managedIds: {'tavily'},
      );
      final json = jsonDecode(text) as Map<String, dynamic>;
      final servers = (json['mcp'] as Map)['servers'] as Map;
      final env = (servers['tavily'] as Map)['environment'] as Map;
      expect(env['TAVILY_API_KEY'], '{env:TAVILY_API_KEY}');
    });

    test('expands embedded env placeholders using provided environment', () {
      final server = McpServerEntry(
        id: 'aseprite',
        name: 'Aseprite',
        transport: McpTransport.stdio,
        command: 'uv',
        args: const ['run', '-m', 'aseprite_mcp'],
        env: const {
          'ASEPRITE_PATH':
              r'${env:USERPROFILE}/Downloads/aseprite/aseprite.exe',
        },
        enabled: true,
      );
      final text = McpClientConfig.upsertOpenCodeJson(
        null,
        servers: [server],
        managedIds: {'aseprite'},
        environment: const {'USERPROFILE': r'C:\Users\Demo'},
      );
      final json = jsonDecode(text) as Map<String, dynamic>;
      final servers = (json['mcp'] as Map)['servers'] as Map;
      final env = (servers['aseprite'] as Map)['environment'] as Map;
      expect(
        env['ASEPRITE_PATH'],
        r'C:\Users\Demo/Downloads/aseprite/aseprite.exe',
      );
      // 确保 JSON 文本里反斜杠已转义，避免 OpenCode 文本替换后破坏解析
      expect(text, contains(r'C:\\Users\\Demo/Downloads/aseprite/aseprite.exe'));
    });

    test('diagnoseOpenCodeServer detects missing, mismatched, and deprecated flat location', () {
      const text = '''
{
  "mcp": {
    "servers": {
      "kanbanMCP": {
        "type": "remote",
        "url": "http://wrong"
      }
    }
  }
}
''';
      final missing = McpClientConfig.diagnoseOpenCodeServer(
        '{}',
        server: httpServer,
      );
      expect(missing.missing, isTrue);

      final d = McpClientConfig.diagnoseOpenCodeServer(
        text,
        server: httpServer,
      );
      expect(d.missing, isFalse);
      expect(d.diffs.single.field, 'url');

      const deprecatedFlat = '''
{
  "mcp": {
    "kanbanMCP": {
      "type": "remote",
      "url": "http://127.0.0.1:18765/mcp",
      "enabled": true
    }
  }
}
''';
      final depDiag = McpClientConfig.diagnoseOpenCodeServer(
        deprecatedFlat,
        server: httpServer,
      );
      expect(depDiag.isAligned, isFalse);
      expect(depDiag.diffs.single.field, 'location');
    });

    test('writes OpenCode disabled=true when Hub disabled', () {
      final disabled = httpServer.copyWith(enabled: false);
      final text = McpClientConfig.upsertOpenCodeJson(
        null,
        servers: [disabled],
        managedIds: {'kanbanMCP'},
      );
      final json = jsonDecode(text) as Map<String, dynamic>;
      final servers = (json['mcp'] as Map)['servers'] as Map;
      final entry = servers['kanbanMCP'] as Map;
      expect(entry['disabled'], isTrue);
      expect(entry.containsKey('enabled'), isFalse);
      expect(
        McpClientConfig.diagnoseOpenCodeServer(text, server: disabled).isAligned,
        isTrue,
      );
    });
  });

  group('McpClientConfigReader', () {
    test('parseCursorServers reads http and stdio', () {
      const text = '''
{
  "mcpServers": {
    "kanbanMCP": { "url": "http://127.0.0.1:18765/mcp", "type": "http" },
    "filesystem": {
      "command": "npx",
      "args": ["-y", "fs"],
      "env": { "FOO": "bar" },
      "cwd": "C:\\\\work"
    },
    "hubMCP": { "url": "http://127.0.0.1:1/mcp" }
  }
}
''';
      final servers = McpClientConfigReader.parseCursorServers(text);
      expect(servers.map((s) => s.id), ['kanbanMCP', 'filesystem']);
      expect(servers.first.transport, McpTransport.http);
      expect(servers.first.enabled, isTrue);
      expect(servers.last.command, 'npx');
      expect(servers.last.env['FOO'], 'bar');
    });

    test('parseCodexServers reads tables and preserves enabled state', () {
      final text = '''
[mcp_servers.kanbanMCP]
enabled = false
url = "http://127.0.0.1:18765/mcp"

[mcp_servers.filesystem]
command = "npx"
args = ["-y", "fs"]
cwd = "C:\\\\work"

[mcp_servers.filesystem.env]
FOO = "bar"
''';
      final servers = McpClientConfigReader.parseCodexServers(text);
      expect(servers.map((s) => s.id), containsAll(['kanbanMCP', 'filesystem']));
      final kanban = servers.firstWhere((s) => s.id == 'kanbanMCP');
      expect(kanban.enabled, isFalse);
      final fs = servers.firstWhere((s) => s.id == 'filesystem');
      expect(fs.enabled, isTrue);
    });

    test('parseOpenCodeServers reads v2 mcp.servers and legacy flat mcp with JSONC', () {
      const text = '''
{
  // comment
  "mcp": {
    "servers": {
      "kanbanMCP": {
        "type": "remote",
        "url": "http://127.0.0.1:18765/mcp"
      },
      "filesystem": {
        "type": "local",
        "command": ["npx", "-y", "fs"],
        "environment": { "FOO": "{env:FOO}" },
        "disabled": true
      }
    },
    "legacyFlat": {
      "type": "remote",
      "url": "http://127.0.0.1:9999/mcp",
      "enabled": false
    }
  }
}
''';
      final servers = McpClientConfigReader.parseOpenCodeServers(text);
      expect(servers.length, 3);
      final remote = servers.firstWhere((s) => s.id == 'kanbanMCP');
      expect(remote.enabled, isTrue);
      final local = servers.firstWhere((s) => s.id == 'filesystem');
      expect(local.command, 'npx');
      expect(local.args, ['-y', 'fs']);
      expect(local.env['FOO'], r'${env:FOO}');
      expect(local.enabled, isFalse);
      final legacy = servers.firstWhere((s) => s.id == 'legacyFlat');
      expect(legacy.enabled, isFalse);
    });

    test('parseOpenCodeServers deduplicates case-variant entries preferring mcp.servers', () {
      const text = '''
{
  "mcp": {
    "servers": {
      "unityMCP": {
        "type": "remote",
        "url": "http://127.0.0.1:8080/mcp"
      }
    },
    "unitymcp": {
      "type": "remote",
      "url": "http://127.0.0.1:9090/mcp"
    },
    "kanbanmcp": {
      "type": "remote",
      "url": "http://127.0.0.1:1/mcp"
    },
    "kanbanMCP": {
      "type": "remote",
      "url": "http://127.0.0.1:2/mcp"
    }
  }
}
''';
      final servers = McpClientConfigReader.parseOpenCodeServers(text);
      expect(servers.length, 2);
      final unity = servers.firstWhere((s) => s.id.toLowerCase() == 'unitymcp');
      expect(unity.id, 'unityMCP');
      expect(unity.url, 'http://127.0.0.1:8080/mcp');
      expect(servers.where((s) => s.id.toLowerCase() == 'kanbanmcp'), hasLength(1));
    });
  });

  group('McpClientAlignReport', () {
    test('formats missing and field reasons', () {
      const report = McpClientAlignReport(
        platform: AgentPlatformId.cursor,
        status: McpClientAlignStatus.incomplete,
        missingServerIds: ['hubMCP', 'filesystem'],
        fieldDiffs: [
          McpClientFieldDiff(
            serverId: 'kanbanMCP',
            field: 'url',
            expected: 'a',
            actual: 'b',
          ),
        ],
      );
      expect(report.reasonText, contains('缺少 hubMCP、filesystem'));
      expect(report.reasonText, contains('kanbanMCP.url 不一致'));
      expect(report.prefixedReason, startsWith('Cursor：'));
      expect(report.shortLabel, '未对齐');
    });

    test('formats file missing and parse error', () {
      const missing = McpClientAlignReport(
        platform: AgentPlatformId.codex,
        status: McpClientAlignStatus.fileMissing,
      );
      expect(missing.reasonText, '配置文件不存在');
      expect(missing.shortLabel, '配置文件不存在');

      const parse = McpClientAlignReport(
        platform: AgentPlatformId.cursor,
        status: McpClientAlignStatus.parseError,
        parseErrorMessage: 'Unexpected character',
      );
      expect(parse.reasonText, contains('配置解析失败'));
      expect(parse.reasonText, contains('Unexpected character'));
    });

    test('formats rmcp_client missing', () {
      const report = McpClientAlignReport(
        platform: AgentPlatformId.codex,
        status: McpClientAlignStatus.incomplete,
        rmcpClientMissing: true,
      );
      expect(report.reasonText, '缺少 rmcp_client');
      expect(report.prefixedReason, 'Codex：缺少 rmcp_client');
    });
  });

  group('Wave 4 TOML escaping & disabled Cursor diagnosis', () {
    test('round-trips control escapes in Codex TOML env values', () {
      const server = McpServerEntry(
        id: 'toml-esc',
        name: 'Esc',
        transport: McpTransport.stdio,
        command: 'node',
        env: {
          'MULTI': 'line1\nline2\r\n\t"quoted"\\end',
        },
      );
      final toml = McpClientConfig.upsertCodexToml(
        null,
        servers: [server],
        managedIds: {server.id},
      );
      expect(toml, contains(r'line1\nline2\r\n\t\"quoted\"\\end'));
      final diag = McpClientConfig.diagnoseCodexServer(toml, server: server);
      expect(diag.isAligned, isTrue);
    });

    test('diagnoseCursorServer treats disabled server as aligned on empty config', () {
      const disabled = McpServerEntry(
        id: 'off-srv',
        name: 'Off',
        transport: McpTransport.stdio,
        command: 'node',
        enabled: false,
      );
      expect(
        McpClientConfig.diagnoseCursorServer(null, server: disabled).missing,
        isFalse,
      );
      expect(
        McpClientConfig.diagnoseCursorServer('{}', server: disabled).missing,
        isFalse,
      );
      expect(
        McpClientConfig.diagnoseCursorServer(
          null,
          server: disabled.copyWith(enabled: true),
        ).missing,
        isTrue,
      );
    });

    test('P1-07 CodexMcpTomlRewriter preserves [[array_of_tables]] and handles commented headers', () {
      const source = '''
[mcp_servers.demo] # inline comment
command = "node"

[mcp_servers."my]demo"]
command = "python"

[other]
desc = """
[mcp_servers.demo]
not a header
"""

[foo]]
x = 1

[[mcp_servers.notes]]
title = "keep-me"
''';
      final stripped = CodexMcpTomlRewriter.stripServerTables(
        source,
        'demo',
        keepNested: true,
        canonicalId: 'demo',
      );
      expect(stripped.text, isNot(contains('[mcp_servers.demo] # inline comment')));
      expect(stripped.text, contains('[mcp_servers."my]demo"]'));
      expect(stripped.text, contains('not a header'));
      expect(stripped.text, contains('[foo]]'));
      expect(stripped.text, contains('[[mcp_servers.notes]]'));
      expect(stripped.text, contains('title = "keep-me"'));
    });

    test('P1-07 diagnoseOpenCodeServer reports missing env var as diff without throwing', () {
      const config = '''
{
  "mcp": {
    "servers": {
      "env-srv": {
        "type": "local",
        "command": ["node", "index.js"]
      }
    }
  }
}
''';
      const srv = McpServerEntry(
        id: 'env-srv',
        name: 'EnvSrv',
        transport: McpTransport.stdio,
        command: 'node',
        args: ['index.js'],
        env: {'TOKEN': r'${env:NON_EXISTENT_TEST_VAR_XYZ}'},
      );
      final diag = McpClientConfig.diagnoseOpenCodeServer(
        config,
        server: srv,
        environment: const {},
      );
      expect(diag.missing, isFalse);
      expect(diag.diffs.any((d) => d.field == 'environment'), isTrue);
    });

    test('P1-LOW HookTargetFilter matches quoted command and rejects suffixed scripts', () {
      expect(
        HookTargetFilter.isAntigravityOnlyCommand(
          'node "dangling-choice-guard.mjs"',
        ),
        isTrue,
      );
      expect(
        HookTargetFilter.isAntigravityOnlyCommand(
          r'node "C:\hooks\dangling-choice-guard.js" --flag',
        ),
        isTrue,
      );
      expect(
        HookTargetFilter.isAntigravityOnlyCommand(
          'node dangling-choice-guard.mjs-v2.js',
        ),
        isFalse,
      );
    });
  });

  group('W1-M1 extraHeadersByServerId across all 4 clients', () {
    const hubEntry = McpServerEntry(
      id: 'hubMCP',
      name: 'Agent Hub',
      transport: McpTransport.http,
      url: 'http://127.0.0.1:18766/mcp',
      enabled: true,
      builtIn: true,
    );
    const headers = {'Authorization': 'Bearer tok_abc_123'};
    const extraHeaders = {'hubMCP': headers};

    test('Cursor, Antigravity, OpenCode, and Codex inject and diagnose headers without leaking into reader', () {
      // Cursor
      final cursorText = McpClientConfig.upsertCursorJson(
        null,
        servers: [hubEntry],
        managedIds: {'hubMCP'},
        extraHeadersByServerId: extraHeaders,
      );
      final cursorJson = jsonDecode(cursorText) as Map<String, dynamic>;
      expect(
        ((cursorJson['mcpServers'] as Map)['hubMCP'] as Map)['headers'],
        headers,
      );
      expect(
        McpClientConfig.diagnoseCursorServer(
          cursorText,
          server: hubEntry,
          expectedHeaders: headers,
        ).isAligned,
        isTrue,
      );
      expect(
        McpClientConfig.diagnoseCursorServer(
          cursorText,
          server: hubEntry,
          expectedHeaders: const {'Authorization': 'Bearer rotated'},
        ).diffs.map((d) => d.field),
        contains('headers'),
      );

      // Antigravity
      final agyText = McpClientConfig.upsertAntigravityJson(
        null,
        servers: [hubEntry],
        managedIds: {'hubMCP'},
        extraHeadersByServerId: extraHeaders,
      );
      final agyJson = jsonDecode(agyText) as Map<String, dynamic>;
      expect(
        ((agyJson['mcpServers'] as Map)['hubMCP'] as Map)['headers'],
        headers,
      );
      expect(
        McpClientConfig.diagnoseAntigravityServer(
          agyText,
          server: hubEntry,
          expectedHeaders: headers,
        ).isAligned,
        isTrue,
      );
      expect(
        McpClientConfig.diagnoseAntigravityServer(
          agyText,
          server: hubEntry,
          expectedHeaders: const {'Authorization': 'Bearer rotated'},
        ).diffs.map((d) => d.field),
        contains('headers'),
      );

      // OpenCode
      final ocText = McpClientConfig.upsertOpenCodeJson(
        null,
        servers: [hubEntry],
        managedIds: {'hubMCP'},
        extraHeadersByServerId: extraHeaders,
      );
      final ocJson = jsonDecode(ocText) as Map<String, dynamic>;
      expect(
        (((ocJson['mcp'] as Map)['servers'] as Map)['hubMCP'] as Map)['headers'],
        headers,
      );
      expect(
        McpClientConfig.diagnoseOpenCodeServer(
          ocText,
          server: hubEntry,
          expectedHeaders: headers,
        ).isAligned,
        isTrue,
      );
      expect(
        McpClientConfig.diagnoseOpenCodeServer(
          ocText,
          server: hubEntry,
          expectedHeaders: const {'Authorization': 'Bearer rotated'},
        ).diffs.map((d) => d.field),
        contains('headers'),
      );

      // Codex
      final codexText = McpClientConfig.upsertCodexToml(
        null,
        servers: [hubEntry],
        managedIds: {'hubMCP'},
        extraHeadersByServerId: extraHeaders,
      );
      expect(codexText, contains('http_headers = { Authorization = "Bearer tok_abc_123" }'));
      expect(
        McpClientConfig.diagnoseCodexServer(
          codexText,
          server: hubEntry,
          expectedHeaders: headers,
        ).isAligned,
        isTrue,
      );
      expect(
        McpClientConfig.diagnoseCodexServer(
          codexText,
          server: hubEntry,
          expectedHeaders: const {'Authorization': 'Bearer rotated'},
        ).diffs.map((d) => d.field),
        contains('http_headers'),
      );

      // Reader ignores ephemeral headers on non-hubMCP servers too
      final customHttp = httpServer.copyWith(id: 'customRemote');
      final customCursor = McpClientConfig.upsertCursorJson(
        null,
        servers: [customHttp],
        extraHeadersByServerId: const {'customRemote': headers},
      );
      final customCodex = McpClientConfig.upsertCodexToml(
        null,
        servers: [customHttp],
        extraHeadersByServerId: const {'customRemote': headers},
      );
      final customOc = McpClientConfig.upsertOpenCodeJson(
        null,
        servers: [customHttp],
        extraHeadersByServerId: const {'customRemote': headers},
      );
      final customAgy = McpClientConfig.upsertAntigravityJson(
        null,
        servers: [customHttp],
        extraHeadersByServerId: const {'customRemote': headers},
      );
      expect(McpClientConfigReader.parseCursorServers(customCursor).single.toJson().containsKey('headers'), isFalse);
      expect(McpClientConfigReader.parseCodexServers(customCodex).single.toJson().containsKey('headers'), isFalse);
      expect(McpClientConfigReader.parseOpenCodeServers(customOc).single.toJson().containsKey('headers'), isFalse);
      expect(McpClientConfigReader.parseAntigravityServers(customAgy).single.toJson().containsKey('headers'), isFalse);
    });

    test('McpClientConfigurator configure and diagnoseAll propagate extraHeadersByServerId in isolated profile', () async {
      final tempHome = await Directory.systemTemp.createTemp('cfg_headers_');
      addTearDown(() async {
        McpPaths.resetOpenCodePathCache();
        if (await tempHome.exists()) {
          await tempHome.delete(recursive: true);
        }
      });

      await McpPaths.withProfile(tempHome, () async {
        McpPaths.resetOpenCodePathCache();
        for (final platform in const [
          AgentPlatformId.cursor,
          AgentPlatformId.antigravity,
          AgentPlatformId.openCode,
          AgentPlatformId.codex,
        ]) {
          final writeResult = await McpClientConfigurator.configure(
            platform,
            servers: const [hubEntry],
            extraHeadersByServerId: extraHeaders,
          );
          expect(writeResult.ok, isTrue, reason: '${platform.name}: ${writeResult.message}');

          final alignedReport = await McpClientConfigurator.diagnoseAll(
            platform,
            servers: const [hubEntry],
            extraHeadersByServerId: extraHeaders,
          );
          expect(alignedReport.isAligned, isTrue, reason: platform.name);

          final rotatedReport = await McpClientConfigurator.diagnoseAll(
            platform,
            servers: const [hubEntry],
            extraHeadersByServerId: const {
              'hubMCP': {'Authorization': 'Bearer new-rotated-token'},
            },
          );
          expect(rotatedReport.isAligned, isFalse, reason: platform.name);
          expect(rotatedReport.fieldDiffs, isNotEmpty, reason: platform.name);
        }
      });
    });
  });
}

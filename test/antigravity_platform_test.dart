import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:mcp_hub/common/agent_platforms.dart';
import 'package:mcp_hub/features/skill_sync/agent_resource_kind.dart';
import 'package:mcp_hub/models/mcp_server_entry.dart';
import 'package:mcp_hub/models/mcp_transport.dart';
import 'package:mcp_hub/services/mcp_client_config.dart';
import 'package:mcp_hub/services/mcp_client_config_reader.dart';
import 'package:mcp_hub/services/mcp_paths.dart';

void main() {
  group('Antigravity platform', () {
    test('registers MCP, Skill, Rule and Hook locations as authoritative source', () {
      final platform = AgentPlatforms.antigravity;
      expect(
        AgentPlatforms.mcpConfigurable.map((e) => e.id),
        contains(platform.id),
      );
      expect(platform.mcpConfig?.format, AgentMcpConfigFormat.antigravityJson);
      expect(platform.webDavAuthoritative, isTrue);
      expect(platform.skillConversionFromCursor, isFalse);
      expect(AgentPlatformId.antigravity.label, 'Antigravity');
      expect(platform.mcpConfigFilePath, McpPaths.antigravityMcpConfigPath);
      expect(
        platform.mcpConfigDirectoryPath,
        McpPaths.antigravityConfigDirectory,
      );
      expect(
        platform.localResourcePath(AgentResourceKind.skill),
        McpPaths.antigravitySkillsPath,
      );
      expect(
        platform.localResourcePath(AgentResourceKind.rule),
        McpPaths.antigravityGeminiMdPath,
      );
      expect(platform.localResourcePath(AgentResourceKind.command), isNull);
      expect(
        platform.localResourcePath(AgentResourceKind.hook),
        McpPaths.antigravityHooksPath,
      );
    });

    test('acts as authoritative source and Cursor converts Skill, Rule and Hook', () {
      for (final resource in AgentResourceKind.values) {
        expect(resource.canConvertTo(AgentPlatformId.antigravity), isFalse);
        final expectedLocal = resource != AgentResourceKind.command;
        expect(
          resource.supportsLocalPath(AgentPlatformId.antigravity),
          expectedLocal,
        );
      }
      expect(AgentPlatforms.cursor.webDavAuthoritative, isFalse);
      expect(AgentPlatforms.cursor.skillConversionFromCursor, isTrue);
      expect(AgentResourceKind.skill.canConvertTo(AgentPlatformId.cursor), isTrue);
      expect(AgentResourceKind.rule.canConvertTo(AgentPlatformId.cursor), isTrue);
      expect(AgentResourceKind.hook.canConvertTo(AgentPlatformId.cursor), isTrue);
    });

    test('tryParse accepts Antigravity aliases', () {
      expect(
        AgentPlatformDefinition.tryParse('antigravity'),
        AgentPlatformId.antigravity,
      );
      expect(
        AgentPlatformDefinition.tryParse('Google Antigravity'),
        AgentPlatformId.antigravity,
      );
      expect(
        AgentPlatformDefinition.tryParse('agy'),
        AgentPlatformId.antigravity,
      );
    });
  });

  group('Antigravity MCP config', () {
    McpServerEntry server({
      required String id,
      McpTransport transport = McpTransport.stdio,
      String? command,
      List<String> args = const [],
      Map<String, String> env = const {},
      String? cwd,
      String? url,
      bool enabled = true,
    }) {
      return McpServerEntry(
        id: id,
        name: id,
        transport: transport,
        command: command,
        args: args,
        env: env,
        cwd: cwd,
        url: url,
        enabled: enabled,
      );
    }

    test('writes serverUrl / disabled and keeps unrelated entries', () {
      final stdio = server(
        id: 'filesystem',
        command: 'npx',
        args: ['-y', 'pkg'],
        env: {'FOO': 'bar'},
        cwd: r'C:\work',
        enabled: false,
      );
      final http = server(
        id: 'remote',
        transport: McpTransport.http,
        url: 'http://127.0.0.1:18765/mcp',
      );
      const existing = '''
{
  "mcpServers": {
    "other": { "command": "keep-me" },
    "remote": { "url": "http://legacy" }
  }
}
''';

      final text = McpClientConfig.upsertAntigravityJson(
        existing,
        servers: [stdio, http],
        managedIds: {'filesystem', 'remote'},
      );
      final root = jsonDecode(text) as Map<String, dynamic>;
      final servers = root['mcpServers'] as Map<String, dynamic>;

      expect(servers['other']['command'], 'keep-me');
      final stdioEntry = servers['filesystem'] as Map<String, dynamic>;
      expect(stdioEntry['command'], 'npx');
      expect(stdioEntry['args'], ['-y', 'pkg']);
      expect(stdioEntry['env'], {'FOO': 'bar'});
      expect(stdioEntry['cwd'], r'C:\work');
      expect(stdioEntry['disabled'], isTrue);
      final httpEntry = servers['remote'] as Map<String, dynamic>;
      expect(httpEntry['serverUrl'], 'http://127.0.0.1:18765/mcp');
      expect(httpEntry.containsKey('url'), isFalse);
      expect(httpEntry.containsKey('type'), isFalse);
      expect(httpEntry.containsKey('disabled'), isFalse);

      expect(
        McpClientConfig.diagnoseAntigravityServer(
          text,
          server: stdio,
        ).isAligned,
        isTrue,
      );
      expect(
        McpClientConfig.diagnoseAntigravityServer(text, server: http).isAligned,
        isTrue,
      );

      final parsed = McpClientConfigReader.parseAntigravityServers(text);
      final parsedById = {for (final s in parsed) s.id: s};
      expect(parsedById['filesystem']!.enabled, isFalse);
      expect(parsedById['remote']!.url, 'http://127.0.0.1:18765/mcp');
    });

    test('removeIds drops managed entries only', () {
      final text = McpClientConfig.upsertAntigravityJson(
        '{"mcpServers":{"a":{"command":"x"},"b":{"command":"y"}}}',
        servers: const [],
        managedIds: {'a'},
        removeIds: {'a'},
      );
      final root = jsonDecode(text) as Map<String, dynamic>;
      expect((root['mcpServers'] as Map<String, dynamic>).keys, ['b']);
    });
  });
}

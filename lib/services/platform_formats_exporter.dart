import 'dart:convert';
import 'dart:io';

import '../common/agent_platforms.dart';
import '../common/resilient_file_ops.dart';
import '../features/app_update/app_update_constants.dart';
import '../features/skill_sync/agent_resource_kind.dart';
import 'mcp_paths.dart';

/// 导出本机 `~/.mcp-hub/platform-formats.json`：
/// 将 Hub 支持的平台注册表、MCP/Skill/Rule/Hook/Command 输出格式契约及对应转换器源码路径
/// 以纯元数据形式落盘（零密钥、零本机用户名绝对路径），供外部雷达（如 `ken-skill-radar`）
/// 监测下游平台格式漂移与可简化兼容层。
abstract final class PlatformFormatsExporter {
  static const int schemaVersion = 1;

  static const String remoteRepoUrl =
      'https://github.com/${AppUpdateConstants.owner}/${AppUpdateConstants.repo}';

  /// 最近一次对照代码与官方规范核验各平台格式的日期。
  static const String lastVerifiedDate = '2026-12-15';

  /// 构建完整的平台格式契约文档对象。
  static Map<String, Object?> buildDocument({required String appVersion}) {
    final platforms = <String, Object?>{};
    for (final def in AgentPlatforms.all) {
      platforms[def.wireName] = _buildPlatformEntry(def);
    }
    return <String, Object?>{
      'schema_version': schemaVersion,
      'app_version': appVersion,
      'primary_source': AgentPlatforms.antigravity.wireName,
      'remote_repo': remoteRepoUrl,
      'last_verified': lastVerifiedDate,
      'platforms': platforms,
    };
  }

  /// 序列化为稳定、确定性的带缩进 JSON（不含随机时间戳，便于按字节跳过重复写入）。
  static String encodeDocument({required String appVersion}) {
    const encoder = JsonEncoder.withIndent('  ');
    return '${encoder.convert(buildDocument(appVersion: appVersion))}\n';
  }

  /// 导出契约到 [outputPath]（默认 `~/.mcp-hub/platform-formats.json`）。
  ///
  /// 内容未变化或当前运行平台无本地路径时返回 `false`；实际写入返回 `true`。
  static Future<bool> export({
    String? outputPath,
    required String appVersion,
  }) async {
    final targetPath = outputPath ?? McpPaths.platformFormatsPath;
    if (targetPath == null || targetPath.isEmpty) {
      return false;
    }
    final resolvedVersion = appVersion.trim().isEmpty
        ? 'unknown'
        : appVersion.trim();
    final content = encodeDocument(appVersion: resolvedVersion);
    return ResilientFileOps.writeStringIfChanged(File(targetPath), content);
  }

  static Map<String, Object?> _buildPlatformEntry(AgentPlatformDefinition def) {
    final isPrimary = def.id == AgentPlatformId.antigravity;
    final mcpMeta = _mcpContract(def);
    final resources = <String, Object?>{};
    for (final kind in AgentResourceKind.values) {
      resources[kind.wireName] = _resourceContract(def.id, kind);
    }
    return <String, Object?>{
      'label': def.label,
      'role': isPrimary ? 'primary_source' : 'downstream_target',
      'mcp': mcpMeta,
      'resources': resources,
      'adapter_files': _adapterFiles(def.id),
      'format_docs': _formatDocs(def.id),
      'last_verified': lastVerifiedDate,
    };
  }

  static Map<String, Object?> _mcpContract(AgentPlatformDefinition def) {
    final mcp = def.mcpConfig;
    if (mcp == null) {
      return <String, Object?>{
        'supported': false,
        'status': def.id == AgentPlatformId.doubao
            ? 'unsupported'
            : 'unconfirmed',
        'path': null,
        'format': null,
        'schema_summary': def.id == AgentPlatformId.doubao
            ? '豆包连接器仅在客户端界面配置，无用户可写本地 MCP 配置文件'
            : '尚无已确认的本地 MCP 配置文件格式',
      };
    }
    return <String, Object?>{
      'supported': true,
      'status': def.id == AgentPlatformId.antigravity
          ? 'primary_source'
          : 'supported',
      'path': _portableMcpPath(def.id),
      'format': mcp.format.name,
      'schema_summary': _mcpFormatSummary(mcp.format),
    };
  }

  static String? _portableMcpPath(AgentPlatformId id) => switch (id) {
    AgentPlatformId.antigravity => '~/.gemini/config/mcp_config.json',
    AgentPlatformId.cursor => '~/.cursor/mcp.json',
    AgentPlatformId.codex => '~/.codex/config.toml',
    AgentPlatformId.openCode => '~/.config/opencode/opencode.json',
    AgentPlatformId.workBuddy => '~/.workbuddy/mcp.json',
    AgentPlatformId.workBuddyAi => '~/.workbuddy-ai/mcp.json',
    AgentPlatformId.deepSeekHarness => '~/.dsh/cordis.patch.yml',
    AgentPlatformId.doubao => null,
  };

  static String _mcpFormatSummary(AgentMcpConfigFormat format) =>
      switch (format) {
        AgentMcpConfigFormat.antigravityJson =>
          'JSON mcpServers; HTTP uses serverUrl; disabled flag preserves inactive entries',
        AgentMcpConfigFormat.cursorJson =>
          'JSON mcpServers; HTTP uses url + type:http; disabled entries are omitted',
        AgentMcpConfigFormat.codexToml =>
          'TOML [mcp_servers.<id>] with quoted special keys; disabled uses enabled = false; no legacy [features].rmcp_client',
        AgentMcpConfigFormat.openCodeJson =>
          'OpenCode 2.x JSON/JSONC mcp.servers + disabled flag (migrates legacy flat entries)',
        AgentMcpConfigFormat.cordisPatchYaml =>
          'YAML cordis.patch.yml managed mcp-hub marker block',
      };

  static Map<String, Object?> _resourceContract(
    AgentPlatformId id,
    AgentResourceKind kind,
  ) {
    if (id == AgentPlatformId.antigravity) {
      return switch (kind) {
        AgentResourceKind.skill => {
          'status': 'primary_source',
          'path': '~/.gemini/config/skills',
          'format':
              'SKILL.md YAML frontmatter (name, description, disable-model-invocation)',
        },
        AgentResourceKind.rule => {
          'status': 'primary_source',
          'path': '~/.gemini/GEMINI.md',
          'format': 'Single user-global Markdown file',
        },
        AgentResourceKind.hook => {
          'status': 'primary_source',
          'path': '~/.gemini/config/hooks.json + hooks/',
          'format': 'Synchronous command hooks (hooks.json + script folder)',
        },
        AgentResourceKind.command => {
          'status': 'unconfirmed',
          'path': null,
          'format': 'No confirmed user-global standalone command directory',
        },
      };
    }

    final supported = kind.canConvertTo(id);
    if (!supported) {
      return <String, Object?>{
        'status': _unsupportedStatus(id, kind),
        'path': null,
        'format': _unsupportedReason(id, kind),
      };
    }

    return switch ((id, kind)) {
      (AgentPlatformId.cursor, AgentResourceKind.skill) => {
        'status': 'supported',
        'path': '~/.cursor/skills',
        'format': 'SKILL.md package mirror + .mcp-hub-managed.json',
      },
      (AgentPlatformId.cursor, AgentResourceKind.rule) => {
        'status': 'supported',
        'path': '~/.cursor/rules/common/gemini-sync.mdc',
        'format': 'MDC with frontmatter alwaysApply: true',
      },
      (AgentPlatformId.cursor, AgentResourceKind.hook) => {
        'status': 'supported',
        'path': '~/.cursor/hooks.json + hooks/',
        'format': 'Antigravity -> Cursor hooks.json event mapping + scripts',
      },
      (AgentPlatformId.codex, AgentResourceKind.skill) => {
        'status': 'supported',
        'path': '~/.codex/skills',
        'format':
            'SKILL.md + agents/openai.yaml (allow_implicit_invocation synced from disable-model-invocation) + .mcp-hub-managed.json',
      },
      (AgentPlatformId.codex, AgentResourceKind.rule) => {
        'status': 'supported',
        'path': '~/.codex/AGENTS.md',
        'format':
            'Markdown managed block (<!-- mcp-hub:cursor-rules:begin/end -->)',
      },
      (AgentPlatformId.codex, AgentResourceKind.hook) => {
        'status': 'supported',
        'path': '~/.codex/hooks.json + hooks/',
        'format': '3-layer event -> matcher group -> handler hooks.json',
      },
      (AgentPlatformId.openCode, AgentResourceKind.skill) => {
        'status': 'supported',
        'path': '~/.config/opencode/skills',
        'format':
            'OpenCode frontmatter SKILL.md mirror + .mcp-hub-managed.json',
      },
      (AgentPlatformId.openCode, AgentResourceKind.rule) => {
        'status': 'supported',
        'path': '~/.config/opencode/AGENTS.md',
        'format':
            'Markdown managed block (<!-- mcp-hub:cursor-rules:begin/end -->)',
      },
      (AgentPlatformId.workBuddy, AgentResourceKind.skill) => {
        'status': 'supported',
        'path': '~/.workbuddy/skills',
        'format': 'Standard SKILL.md package mirror + .mcp-hub-managed.json',
      },
      (AgentPlatformId.workBuddy, AgentResourceKind.rule) => {
        'status': 'supported',
        'path': '~/.workbuddy/rules/cursor-sync/gemini-rules.mdc',
        'format': 'Managed subfolder .mdc with alwaysApply: true',
      },
      (AgentPlatformId.workBuddyAi, AgentResourceKind.skill) => {
        'status': 'supported',
        'path': '~/.workbuddy-ai/skills',
        'format': 'Standard SKILL.md package mirror + .mcp-hub-managed.json',
      },
      (AgentPlatformId.workBuddyAi, AgentResourceKind.rule) => {
        'status': 'supported',
        'path': '~/.workbuddy-ai/rules/cursor-sync/gemini-rules.mdc',
        'format': 'Managed subfolder .mdc with alwaysApply: true',
      },
      (AgentPlatformId.deepSeekHarness, AgentResourceKind.skill) => {
        'status': 'supported',
        'path': '~/.dsh/skills',
        'format':
            'kebab-case SKILL.md (name + description required) + .mcp-hub-managed.json',
      },
      (AgentPlatformId.deepSeekHarness, AgentResourceKind.rule) => {
        'status': 'supported',
        'path': '~/.dsh/AGENTS.md',
        'format':
            'Markdown managed block (<!-- mcp-hub:cursor-rules:begin/end -->)',
      },
      (AgentPlatformId.doubao, AgentResourceKind.skill) => {
        'status': 'supported',
        'path':
            '%LOCALAPPDATA%/Doubao/User Data/Default/.doubao/agent_mode/workspace/.user_skills',
        'format': 'Standard SKILL.md package copy + .mcp-hub-managed.json',
      },
      _ => {
        'status': 'unconfirmed',
        'path': null,
        'format': 'Unmapped supported conversion target',
      },
    };
  }

  static String _unsupportedStatus(
    AgentPlatformId id,
    AgentResourceKind kind,
  ) => switch ((id, kind)) {
    (AgentPlatformId.doubao, _) => 'unsupported',
    (AgentPlatformId.openCode, AgentResourceKind.hook) => 'unsupported',
    _ => 'unconfirmed',
  };

  static String _unsupportedReason(
    AgentPlatformId id,
    AgentResourceKind kind,
  ) => switch ((id, kind)) {
    (AgentPlatformId.openCode, AgentResourceKind.hook) =>
      'OpenCode uses TypeScript plugins rather than hooks.json',
    (AgentPlatformId.deepSeekHarness, AgentResourceKind.hook) =>
      'Requires explicit dsh-hooks configPath in cordis; no auto-loaded hooks.json',
    (AgentPlatformId.workBuddy || AgentPlatformId.workBuddyAi, _) =>
      'Desktop Command/Hook directory not yet confirmed',
    (AgentPlatformId.doubao, _) =>
      'Doubao workspace only reads local skills (.user_skills)',
    (_, AgentResourceKind.command) =>
      'Antigravity primary source has no global standalone commands pack',
    _ => 'Not confirmed for automatic conversion',
  };

  static List<String> _adapterFiles(AgentPlatformId id) => switch (id) {
    AgentPlatformId.antigravity => const [
      'lib/common/agent_platforms.dart',
      'lib/services/mcp_paths_io.dart',
      'lib/services/mcp_client_config.dart',
      'lib/features/skill_sync/convert/standard_skill_frontmatter.dart',
    ],
    AgentPlatformId.cursor => const [
      'lib/features/skill_sync/convert/antigravity_to_cursor_converter.dart',
      'lib/features/skill_sync/cursor_conversion.dart',
      'lib/services/mcp_client_config.dart',
    ],
    AgentPlatformId.codex => const [
      'lib/features/skill_sync/convert/cursor_to_codex_skill_converter.dart',
      'lib/features/skill_sync/convert/cursor_to_codex_agents_converter.dart',
      'lib/features/skill_sync/convert/cursor_to_codex_hooks_converter.dart',
      'lib/services/codex_mcp_toml_rewriter.dart',
    ],
    AgentPlatformId.openCode => const [
      'lib/features/skill_sync/convert/cursor_to_opencode_converter.dart',
      'lib/features/skill_sync/convert/opencode_skill_md.dart',
      'lib/services/mcp_client_config.dart',
    ],
    AgentPlatformId.workBuddy || AgentPlatformId.workBuddyAi => const [
      'lib/features/skill_sync/convert/cursor_to_workbuddy_converter.dart',
      'lib/features/skill_sync/workbuddy_conversion.dart',
      'lib/services/mcp_client_config.dart',
    ],
    AgentPlatformId.deepSeekHarness => const [
      'lib/features/skill_sync/convert/cursor_to_deepseek_converter.dart',
      'lib/features/skill_sync/deepseek_conversion.dart',
      'lib/services/dsh_cordis_patch.dart',
    ],
    AgentPlatformId.doubao => const [
      'lib/features/skill_sync/convert/cursor_to_doubao_converter.dart',
      'lib/features/skill_sync/doubao_conversion.dart',
    ],
  };

  static List<String> _formatDocs(AgentPlatformId id) => switch (id) {
    AgentPlatformId.antigravity => const [
      'https://antigravity.google/docs/changelog.md',
    ],
    AgentPlatformId.cursor => const [
      'https://docs.cursor.com/context/rules',
      'https://docs.cursor.com/context/model-context-protocol',
      'https://cursor.com/blog',
    ],
    AgentPlatformId.codex => const [
      'https://github.com/openai/codex/releases',
      'https://developers.openai.com/codex',
    ],
    AgentPlatformId.openCode => const [
      'https://github.com/anomalyco/opencode/releases',
      'https://opencode.ai/docs/config/',
    ],
    AgentPlatformId.workBuddy || AgentPlatformId.workBuddyAi => const [],
    AgentPlatformId.deepSeekHarness => const [],
    AgentPlatformId.doubao => const [],
  };
}

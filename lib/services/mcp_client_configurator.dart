import 'dart:convert';
import 'dart:io';

import '../common/agent_platforms.dart';
import '../common/app_locale.dart';
import '../common/resilient_file_ops.dart';
import '../models/mcp_server_entry.dart';
import '../services/hub_mcp_constants.dart';
import 'mcp_client_config.dart';
import 'mcp_client_config_reader.dart';
import 'mcp_paths.dart';

/// 兼容旧名；新代码请使用 [AgentPlatformId]。
typedef McpClientKind = AgentPlatformId;

/// 客户端 MCP 配置对齐状态类别。
enum McpClientAlignStatus {
  /// 已与 Hub 全部 MCP 对齐
  aligned,

  /// 当前平台不支持读写客户端配置
  platformUnsupported,

  /// 无法解析用户配置路径
  pathUnresolved,

  /// Hub 中没有 MCP
  noServers,

  /// @deprecated 使用 [noServers]。
  @Deprecated('使用 noServers')
  noEnabledServers,

  /// 配置文件不存在
  fileMissing,

  /// 配置文件解析失败
  parseError,

  /// 存在缺失服务器或字段不一致等
  incomplete,
}

/// 一次客户端配置检测的结构化诊断报告。
class McpClientAlignReport {
  const McpClientAlignReport({
    required this.platform,
    required this.status,
    this.configPath,
    this.parseErrorMessage,
    this.missingServerIds = const [],
    this.fieldDiffs = const [],
    this.rmcpClientMissing = false,
    this.extraServerIds = const [],
  });

  final AgentPlatformId platform;

  /// 兼容旧字段名。
  AgentPlatformId get kind => platform;

  final McpClientAlignStatus status;
  final String? configPath;
  final String? parseErrorMessage;
  final List<String> missingServerIds;
  final List<McpClientFieldDiff> fieldDiffs;

  /// 仅 Codex：缺少 `rmcp_client = true`
  final bool rmcpClientMissing;

  /// 客户端配置中有、Hub 目录未登记的 MCP id。
  final List<String> extraServerIds;

  bool get isAligned => status == McpClientAlignStatus.aligned;

  String get clientLabel => AgentPlatforms.labelOf(platform);

  /// 按钮等短标签。
  String get shortLabel => switch (status) {
    McpClientAlignStatus.aligned => tr('已对齐', 'Aligned'),
    McpClientAlignStatus.platformUnsupported => tr('不支持平台', 'Unsupported platform'),
    McpClientAlignStatus.pathUnresolved => tr('路径不可用', 'Path unavailable'),
    McpClientAlignStatus.noServers => tr('无 MCP', 'No MCPs'),
    McpClientAlignStatus.noEnabledServers => tr('无 MCP', 'No MCPs'),
    McpClientAlignStatus.fileMissing => tr('配置文件不存在', 'Configuration file missing'),
    McpClientAlignStatus.parseError => tr('解析失败', 'Parse failed'),
    McpClientAlignStatus.incomplete => _incompleteShortLabel(),
  };

  String _incompleteShortLabel() {
    if (missingServerIds.isNotEmpty &&
        fieldDiffs.isEmpty &&
        !rmcpClientMissing &&
        extraServerIds.isEmpty) {
      return tr('缺少 ${missingServerIds.length} 个 MCP', 'Missing ${missingServerIds.length} MCPs');
    }
    if (extraServerIds.isNotEmpty &&
        missingServerIds.isEmpty &&
        fieldDiffs.isEmpty &&
        !rmcpClientMissing) {
      return tr('${extraServerIds.length} 个未登记', '${extraServerIds.length} unregistered');
    }
    if (fieldDiffs.isNotEmpty &&
        missingServerIds.isEmpty &&
        !rmcpClientMissing) {
      return tr('字段不一致', 'Fields differ');
    }
    return tr('未对齐', 'Not aligned');
  }

  /// 具体原因（不含客户端名前缀），用于汇总与详情。
  String get reasonText {
    switch (status) {
      case McpClientAlignStatus.aligned:
        return tr('已对齐', 'Aligned');
      case McpClientAlignStatus.platformUnsupported:
        return tr('不支持当前平台', 'Unsupported platform');
      case McpClientAlignStatus.pathUnresolved:
        return tr('配置路径不可用', 'Configuration path unavailable');
      case McpClientAlignStatus.noServers:
        return tr('无 MCP', 'No MCPs');
      case McpClientAlignStatus.noEnabledServers:
        return tr('无 MCP', 'No MCPs');
      case McpClientAlignStatus.fileMissing:
        return tr('配置文件不存在', 'Configuration file missing');
      case McpClientAlignStatus.parseError:
        final detail = parseErrorMessage;
        return detail == null || detail.isEmpty
            ? tr('配置解析失败', 'Configuration parse failed')
            : tr('配置解析失败：$detail', 'Configuration parse failed: $detail');
      case McpClientAlignStatus.incomplete:
        return _incompleteReasonText();
    }
  }

  String _incompleteReasonText() {
    final parts = <String>[];
    if (missingServerIds.isNotEmpty) {
      parts.add(
        tr('缺少 ${missingServerIds.join('、')}', 'Missing ${missingServerIds.join(', ')}'),
      );
    }
    if (extraServerIds.isNotEmpty) {
      parts.add(
        tr('未登记 ${extraServerIds.join('、')}', 'Unregistered ${extraServerIds.join(', ')}'),
      );
    }
    if (fieldDiffs.isNotEmpty) {
      final seen = <String>{};
      final unique = <String>[];
      for (final diff in fieldDiffs) {
        if (seen.add(diff.label)) unique.add(diff.label);
      }
      parts.add(
        tr('${unique.join('、')} 不一致', '${unique.join(', ')} differ'),
      );
    }
    if (rmcpClientMissing) {
      parts.add(tr('缺少 rmcp_client', 'Missing rmcp_client'));
    }
    return parts.isEmpty
        ? tr('未对齐', 'Not aligned')
        : parts.join(tr('；', '; '));
  }

  /// 带客户端前缀的说明，例如 `Cursor：缺少 hubMCP`。
  String get prefixedReason => '$clientLabel：$reasonText';
}

class McpConfigureResult {
  const McpConfigureResult({
    required this.ok,
    required this.message,
    this.path,
  });

  final bool ok;
  final String message;
  final String? path;
}

/// 从客户端配置导入 Hub 未登记 MCP 的结果。
class McpClientImportResult {
  const McpClientImportResult({
    required this.ok,
    required this.message,
    this.imported = const [],
    this.skippedIds = const [],
    this.extraByPlatform = const {},
  });

  final bool ok;
  final String message;

  /// 已解析并拟加入 Hub 的条目（调用方写入目录）。
  final List<McpServerEntry> imported;

  /// Hub 中已存在而跳过的 id。
  final List<String> skippedIds;

  /// 各客户端配置里存在、Hub 未登记的 id（用于诊断展示）。
  final Map<AgentPlatformId, List<String>> extraByPlatform;

  int get importedCount => imported.length;

  McpClientImportResult copyWith({String? message}) {
    return McpClientImportResult(
      ok: ok,
      message: message ?? this.message,
      imported: imported,
      skippedIds: skippedIds,
      extraByPlatform: extraByPlatform,
    );
  }
}

/// Write Hub servers into registered client global configs.
abstract final class McpClientConfigurator {
  /// 结构化诊断：检查 Hub 中全部 MCP 是否已转换并对齐。
  static Future<McpClientAlignReport> diagnoseAll(
    AgentPlatformId platform, {
    required List<McpServerEntry> servers,
    Map<String, Map<String, String>> extraHeadersByServerId = const {},
  }) async {
    if (!McpPaths.isDesktopSupported) {
      return McpClientAlignReport(
        platform: platform,
        status: McpClientAlignStatus.platformUnsupported,
      );
    }

    final definition = AgentPlatforms.of(platform);
    final mcpConfig = definition.mcpConfig;
    if (mcpConfig == null) {
      return McpClientAlignReport(
        platform: platform,
        status: McpClientAlignStatus.platformUnsupported,
      );
    }

    final path = mcpConfig.configFilePath();
    if (path == null) {
      return McpClientAlignReport(
        platform: platform,
        status: McpClientAlignStatus.pathUnresolved,
      );
    }

    if (servers.isEmpty) {
      return McpClientAlignReport(
        platform: platform,
        status: McpClientAlignStatus.noServers,
        configPath: path,
        extraServerIds: await _extraServerIds(platform, hubIds: const {}),
      );
    }

    final file = File(path);
    if (!await file.exists()) {
      return McpClientAlignReport(
        platform: platform,
        status: McpClientAlignStatus.fileMissing,
        configPath: path,
        missingServerIds: servers.map((s) => s.id).toList(),
      );
    }

    late final String text;
    try {
      text = await file.readAsString();
    } catch (error) {
      return McpClientAlignReport(
        platform: platform,
        status: McpClientAlignStatus.parseError,
        configPath: path,
        parseErrorMessage: error.toString(),
      );
    }

    Map<dynamic, dynamic>? decodedRoot;
    if (_usesJsonRootValidation(mcpConfig.format) && text.trim().isNotEmpty) {
      try {
        final decoded = mcpConfig.format == AgentMcpConfigFormat.openCodeJson
            ? McpClientConfig.decodeJsonc(text)
            : jsonDecode(text);
        if (decoded is! Map) {
          return McpClientAlignReport(
            platform: platform,
            status: McpClientAlignStatus.parseError,
            configPath: path,
            parseErrorMessage: tr('根节点必须为对象', 'The root node must be an object'),
          );
        }
        decodedRoot = decoded;
      } on FormatException catch (error) {
        return McpClientAlignReport(
          platform: platform,
          status: McpClientAlignStatus.parseError,
          configPath: path,
          parseErrorMessage: error.message,
        );
      }
    }

    final missing = <String>[];
    final diffs = <McpClientFieldDiff>[];
    for (final server in servers) {
      final McpServerConfigDiagnosis diagnosis;
      try {
        diagnosis = _diagnoseServer(
          mcpConfig.format,
          text,
          server,
          expectedHeaders: extraHeadersByServerId[server.id] ?? const {},
          decodedRoot: decodedRoot,
        );
      } on StateError catch (error) {
        diffs.add(
          McpClientFieldDiff(
            serverId: server.id,
            field: 'environment',
            expected: 'valid config',
            actual: error.message,
          ),
        );
        continue;
      }
      if (diagnosis.missing) {
        missing.add(server.id);
      } else {
        diffs.addAll(diagnosis.diffs);
      }
    }

    final rmcpMissing = false;

    final hubIds = servers.map((s) => s.id).toSet();
    final extraServerIds = _extraServerIdsFromText(
      mcpConfig.format,
      text,
      hubIds: hubIds,
    );

    if (missing.isEmpty && diffs.isEmpty && !rmcpMissing) {
      if (extraServerIds.isEmpty) {
        return McpClientAlignReport(
          platform: platform,
          status: McpClientAlignStatus.aligned,
          configPath: path,
        );
      }
      return McpClientAlignReport(
        platform: platform,
        status: McpClientAlignStatus.incomplete,
        configPath: path,
        extraServerIds: extraServerIds,
      );
    }

    return McpClientAlignReport(
      platform: platform,
      status: McpClientAlignStatus.incomplete,
      configPath: path,
      missingServerIds: missing,
      fieldDiffs: diffs,
      rmcpClientMissing: rmcpMissing,
      extraServerIds: extraServerIds,
    );
  }

  /// 读取某客户端配置文件中的全部 MCP 条目。
  static Future<List<McpServerEntry>> readServersFromClient(
    AgentPlatformId platform,
  ) async {
    final text = await _readClientConfigText(platform);
    if (text == null) return const [];
    final definition = AgentPlatforms.of(platform);
    final mcpConfig = definition.mcpConfig;
    if (mcpConfig == null) return const [];
    return _parseClientServers(mcpConfig.format, text);
  }

  /// 从已登记客户端导入 Hub 中不存在的 MCP（不覆盖已有 id）。
  static Future<McpClientImportResult> importMissingServers({
    required List<McpServerEntry> hubServers,
    List<AgentPlatformId>? sources,
  }) async {
    if (!McpPaths.isDesktopSupported) {
      return McpClientImportResult(
        ok: false,
        message: tr('仅桌面端支持从客户端导入', 'Import from clients is supported on desktop only'),
      );
    }

    final hubIds = hubServers.map((s) => s.id).toSet();
    final platformSources =
        sources ?? AgentPlatforms.mcpConfigurable.map((p) => p.id).toList();
    final extraByPlatform = <AgentPlatformId, List<String>>{};
    final toImport = <McpServerEntry>[];
    final skipped = <String>[];
    final seenImportIds = <String>{};

    for (final platform in platformSources) {
      final parsed = await readServersFromClient(platform);
      final extras = <String>[];
      for (final server in parsed) {
        if (server.id == HubMcpConstants.serverKey || server.builtIn) continue;
        if (hubIds.contains(server.id)) {
          if (!skipped.contains(server.id)) skipped.add(server.id);
          continue;
        }
        extras.add(server.id);
        if (seenImportIds.add(server.id)) {
          toImport.add(
            server.copyWith(
              notes:
                  server.notes ??
                  tr(
                    '从 ${AgentPlatforms.labelOf(platform)} 导入',
                    'Imported from ${AgentPlatforms.labelOf(platform)}',
                  ),
            ),
          );
        }
      }
      if (extras.isNotEmpty) {
        extraByPlatform[platform] = extras;
      }
    }

    if (toImport.isEmpty) {
      return McpClientImportResult(
        ok: true,
        message: tr('客户端配置中没有需要导入的新 MCP', 'No new MCPs to import from clients'),
        skippedIds: skipped,
        extraByPlatform: extraByPlatform,
      );
    }

    final labels = extraByPlatform.entries
        .where((e) => e.value.isNotEmpty)
        .map(
          (e) => tr(
            '${AgentPlatforms.labelOf(e.key)} ${e.value.length} 个',
            '${AgentPlatforms.labelOf(e.key)}: ${e.value.length}',
          ),
        )
        .join(tr('、', ', '));
    return McpClientImportResult(
      ok: true,
      message: tr(
        '可从客户端导入 ${toImport.length} 个 MCP（$labels）',
        '${toImport.length} MCPs can be imported from clients ($labels)',
      ),
      imported: toImport,
      skippedIds: skipped,
      extraByPlatform: extraByPlatform,
    );
  }

  static Future<String?> _readClientConfigText(AgentPlatformId platform) async {
    final definition = AgentPlatforms.of(platform);
    final mcpConfig = definition.mcpConfig;
    if (mcpConfig == null) return null;
    final path = mcpConfig.configFilePath();
    if (path == null) return null;
    final file = File(path);
    if (!await file.exists()) return null;
    try {
      return await file.readAsString();
    } catch (_) {
      return null;
    }
  }

  static Future<List<String>> _extraServerIds(
    AgentPlatformId platform, {
    required Set<String> hubIds,
  }) async {
    final text = await _readClientConfigText(platform);
    final mcpConfig = AgentPlatforms.of(platform).mcpConfig;
    if (text == null || mcpConfig == null) return const [];
    return _extraServerIdsFromText(mcpConfig.format, text, hubIds: hubIds);
  }

  static List<String> _extraServerIdsFromText(
    AgentMcpConfigFormat format,
    String text, {
    required Set<String> hubIds,
  }) {
    final parsed = _parseClientServers(format, text);
    return [
      for (final s in parsed)
        if (!hubIds.contains(s.id) &&
            s.id != HubMcpConstants.serverKey &&
            !s.builtIn)
          s.id,
    ];
  }

  static List<McpServerEntry> _parseClientServers(
    AgentMcpConfigFormat format,
    String text,
  ) => switch (format) {
    AgentMcpConfigFormat.cursorJson => McpClientConfigReader.parseCursorServers(
      text,
    ),
    AgentMcpConfigFormat.codexToml => McpClientConfigReader.parseCodexServers(
      text,
    ),
    AgentMcpConfigFormat.openCodeJson =>
      McpClientConfigReader.parseOpenCodeServers(text),
    AgentMcpConfigFormat.antigravityJson =>
      McpClientConfigReader.parseAntigravityServers(text),
  };

  /// 兼容旧 API；现在检查全部 MCP，而不是仅检查启用项。
  @Deprecated('使用 diagnoseAll')
  static Future<McpClientAlignReport> diagnoseEnabled(
    AgentPlatformId platform, {
    required List<McpServerEntry> servers,
    Map<String, Map<String, String>> extraHeadersByServerId = const {},
  }) => diagnoseAll(
    platform,
    servers: servers,
    extraHeadersByServerId: extraHeadersByServerId,
  );

  /// 兼容封装：是否全部 MCP 已对齐。
  static Future<bool> areEnabledConfigured(
    AgentPlatformId platform, {
    required List<McpServerEntry> servers,
    Map<String, Map<String, String>> extraHeadersByServerId = const {},
  }) async {
    final report = await diagnoseAll(
      platform,
      servers: servers,
      extraHeadersByServerId: extraHeadersByServerId,
    );
    return report.isAligned;
  }

  static Future<McpConfigureResult> configure(
    AgentPlatformId platform, {
    required List<McpServerEntry> servers,
    Set<String> removeIds = const {},
    Map<String, Map<String, String>> extraHeadersByServerId = const {},
  }) async {
    if (!McpPaths.isDesktopSupported) {
      return McpConfigureResult(
        ok: false,
        message: tr(
          '仅桌面端支持一键配置 MCP 客户端',
          'One-click MCP client configuration is supported on desktop only',
        ),
      );
    }

    final definition = AgentPlatforms.of(platform);
    final mcpConfig = definition.mcpConfig;
    if (mcpConfig == null) {
      return McpConfigureResult(
        ok: false,
        message: tr(
          '${definition.label} 暂不支持 MCP 配置写入',
          '${definition.label} does not support MCP configuration writes yet',
        ),
      );
    }

    final path = mcpConfig.configFilePath();
    if (path == null) {
      return McpConfigureResult(
        ok: false,
        message: tr('无法解析用户配置路径', 'Unable to resolve the user configuration path'),
      );
    }

    try {
      final file = File(path);
      await file.parent.create(recursive: true);
      final existing = await file.exists() ? await file.readAsString() : null;
      final managedIds = servers.map((s) => s.id).toSet();
      final next = _upsertConfig(
        mcpConfig.format,
        existing,
        servers: servers,
        managedIds: managedIds,
        removeIds: removeIds,
        extraHeadersByServerId: extraHeadersByServerId,
      );
      await ResilientFileOps.writeStringIfChanged(
        file,
        next,
        keepBackup: mcpConfig.format == AgentMcpConfigFormat.openCodeJson,
      );
      final enabledCount = servers.where((s) => s.enabled).length;
      return McpConfigureResult(
        ok: true,
        path: path,
        message: tr(
          '已同步 ${definition.label}（启用 $enabledCount / ${servers.length}）；请重载 MCP 或重启 ${definition.label}',
          'Synced ${definition.label} (enabled $enabledCount / ${servers.length}); reload MCPs or restart ${definition.label}',
        ),
      );
    } catch (error) {
      return McpConfigureResult(
        ok: false,
        path: path,
        message: tr('写入失败：$error', 'Write failed: $error'),
      );
    }
  }

  static bool _usesJsonRootValidation(AgentMcpConfigFormat format) =>
      format == AgentMcpConfigFormat.cursorJson ||
      format == AgentMcpConfigFormat.openCodeJson ||
      format == AgentMcpConfigFormat.antigravityJson;

  static McpServerConfigDiagnosis _diagnoseServer(
    AgentMcpConfigFormat format,
    String text,
    McpServerEntry server, {
    Map<String, String> expectedHeaders = const {},
    Map<dynamic, dynamic>? decodedRoot,
  }) => switch (format) {
    AgentMcpConfigFormat.cursorJson => McpClientConfig.diagnoseCursorServer(
      text,
      server: server,
      expectedHeaders: expectedHeaders,
      decodedRoot: decodedRoot,
    ),
    AgentMcpConfigFormat.codexToml => McpClientConfig.diagnoseCodexServer(
      text,
      server: server,
      expectedHeaders: expectedHeaders,
    ),
    AgentMcpConfigFormat.openCodeJson => McpClientConfig.diagnoseOpenCodeServer(
      text,
      server: server,
      environment: Platform.environment,
      expectedHeaders: expectedHeaders,
      decodedRoot: decodedRoot,
    ),
    AgentMcpConfigFormat.antigravityJson =>
      McpClientConfig.diagnoseAntigravityServer(
        text,
        server: server,
        expectedHeaders: expectedHeaders,
        decodedRoot: decodedRoot,
      ),
  };

  static String _upsertConfig(
    AgentMcpConfigFormat format,
    String? existing, {
    required List<McpServerEntry> servers,
    required Set<String> managedIds,
    Set<String> removeIds = const {},
    Map<String, Map<String, String>> extraHeadersByServerId = const {},
  }) => switch (format) {
    AgentMcpConfigFormat.cursorJson => McpClientConfig.upsertCursorJson(
      existing,
      servers: servers,
      managedIds: managedIds,
      removeIds: removeIds,
      extraHeadersByServerId: extraHeadersByServerId,
    ),
    AgentMcpConfigFormat.codexToml => McpClientConfig.upsertCodexToml(
      existing,
      servers: servers,
      managedIds: managedIds,
      removeIds: removeIds,
      extraHeadersByServerId: extraHeadersByServerId,
    ),
    AgentMcpConfigFormat.openCodeJson => McpClientConfig.upsertOpenCodeJson(
      existing,
      servers: servers,
      managedIds: managedIds,
      removeIds: removeIds,
      environment: Platform.environment,
      extraHeadersByServerId: extraHeadersByServerId,
      preserveComments: true,
    ),
    AgentMcpConfigFormat.antigravityJson =>
      McpClientConfig.upsertAntigravityJson(
        existing,
        servers: servers,
        managedIds: managedIds,
        removeIds: removeIds,
        extraHeadersByServerId: extraHeadersByServerId,
      ),
  };
}

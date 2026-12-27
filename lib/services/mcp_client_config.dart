import 'dart:convert';

import '../models/mcp_server_entry.dart';
import '../models/mcp_transport.dart';
import 'codex_mcp_toml_rewriter.dart';
import 'mcp_json_config_codec.dart';
import 'open_code_jsonc_editor.dart';

export 'mcp_json_config_codec.dart'
    show McpClientFieldDiff, McpServerConfigDiagnosis;

/// Pure upsert helpers for Cursor `mcp.json` and Codex `config.toml`.
///
/// Ported from the kanban project and generalized for multiple servers
/// (stdio + http), without overwriting unrelated MCP entries.
abstract final class McpClientConfig {
  /// Merge all [servers] into Cursor JSON.
  ///
  /// Cursor 的 `mcp.json` 没有可靠的禁用字段：未启用的托管条目会从配置中移除，
  /// 启用的才写入。否则 IDE 会自己再拉起 stdio / 继续连 HTTP。
  static String upsertCursorJson(
    String? existing, {
    required List<McpServerEntry> servers,
    Set<String> managedIds = const {},
    Set<String> removeIds = const {},
    Map<String, Map<String, String>> extraHeadersByServerId = const {},
  }) => McpJsonConfigCodec.upsertMcpServersJson(
    existing,
    formatErrorMessage: 'Cursor mcp.json 根节点必须是对象',
    servers: servers,
    managedIds: managedIds,
    removeIds: removeIds,
    includeDisabled: false,
    entryBuilder: (server) => _cursorEntry(
      server,
      extraHeaders: extraHeadersByServerId[server.id] ?? const {},
    ),
  );

  static Map<String, dynamic> _cursorEntry(
    McpServerEntry server, {
    Map<String, String> extraHeaders = const {},
  }) => McpJsonConfigCodec.isHttp(server)
      ? McpJsonConfigCodec.buildHttpEntry(
          server,
          urlField: 'url',
          typeValue: 'http',
          extraHeaders: extraHeaders,
        )
      : McpJsonConfigCodec.buildStdioFields(server);

  /// Merge all servers into Codex TOML; remove stale managed tables.
  static String upsertCodexToml(
    String? existing, {
    required List<McpServerEntry> servers,
    Set<String> managedIds = const {},
    Set<String> removeIds = const {},
    Map<String, Map<String, String>> extraHeadersByServerId = const {},
  }) {
    var text = existing ?? '';
    final nestedById = <String, String>{};
    final liveLowers = {
      for (final server in servers) server.id.toLowerCase(),
    };
    final removeLowers = {for (final id in removeIds) id.toLowerCase()};
    final seenLowers = <String>{};
    for (final id in {...managedIds, ...removeIds}) {
      final lower = id.toLowerCase();
      if (!seenLowers.add(lower)) continue;
      final canonicalId = servers
              .where((s) => s.id.toLowerCase() == lower)
              .map((s) => s.id)
              .firstOrNull ??
          id;
      final keepNested =
          liveLowers.contains(lower) && !removeLowers.contains(lower);
      final stripped = CodexMcpTomlRewriter.stripServerTables(
        text,
        id,
        keepNested: keepNested,
        canonicalId: canonicalId,
      );
      text = stripped.text;
      if (keepNested && stripped.nested.isNotEmpty) {
        nestedById[canonicalId] = stripped.nested;
      }
    }
    text = _stripDeprecatedCodexRmcpClient(text);

    final blocks = <String>[];
    for (final server in servers) {
      final extraHeaders = extraHeadersByServerId[server.id] ?? const {};
      final nested = nestedById[server.id];
      if (nested == null || nested.isEmpty) {
        blocks.add(_codexBlock(server, extraHeaders: extraHeaders));
      } else {
        blocks.add('${_codexBlock(server, extraHeaders: extraHeaders)}\n\n$nested');
      }
    }
    if (blocks.isEmpty) {
      final trimmed = text.trimRight();
      return trimmed.isEmpty ? '' : '$trimmed\n';
    }

    final trimmed = text.trimRight();
    final appended = blocks.join('\n\n');
    if (trimmed.isEmpty) return '$appended\n';
    return '$trimmed\n\n$appended\n';
  }

  static String _formatTomlKey(String key) =>
      CodexMcpTomlRewriter.formatTomlKey(key);

  static String _codexBlock(
    McpServerEntry server, {
    Map<String, String> extraHeaders = const {},
  }) {
    final tableKey = _formatTomlKey(server.id);
    final buffer = StringBuffer('[mcp_servers.$tableKey]\n');
    buffer.writeln('enabled = ${server.enabled}');
    switch (server.transport) {
      case McpTransport.http:
        buffer.writeln('url = "${_escapeToml(server.url ?? '')}"');
        if (extraHeaders.isNotEmpty) {
          final pairs = extraHeaders.entries
              .map((e) => '${_formatTomlKey(e.key)} = "${_escapeToml(e.value)}"')
              .join(', ');
          buffer.writeln('http_headers = { $pairs }');
        }
      case McpTransport.stdio:
        buffer.writeln('command = "${_escapeToml(server.command ?? '')}"');
        if (server.args.isNotEmpty) {
          final args = server.args.map((a) => '"${_escapeToml(a)}"').join(', ');
          buffer.writeln('args = [$args]');
        }
        if (server.cwd != null && server.cwd!.isNotEmpty) {
          buffer.writeln('cwd = "${_escapeToml(server.cwd!)}"');
        }
        if (server.env.isNotEmpty) {
          buffer.writeln();
          buffer.writeln('[mcp_servers.$tableKey.env]');
          for (final entry in server.env.entries) {
            buffer.writeln(
              '${_formatTomlKey(entry.key)} = "${_escapeToml(entry.value)}"',
            );
          }
        }
    }
    return buffer.toString().trimRight();
  }

  static String _escapeToml(String value) =>
      CodexMcpTomlRewriter.escapeTomlString(value);

  /// 诊断 Cursor 配置中单个服务器是否与 Hub 期望一致。
  static McpServerConfigDiagnosis diagnoseCursorServer(
    String? existing, {
    required McpServerEntry server,
    Map<String, String> expectedHeaders = const {},
    Map<dynamic, dynamic>? decodedRoot,
  }) {
    if (decodedRoot == null && (existing == null || existing.trim().isEmpty)) {
      return McpServerConfigDiagnosis(
        serverId: server.id,
        missing: server.enabled,
      );
    }
    try {
      final lookup = McpJsonConfigCodec.lookupServerEntry(
        existing,
        serverId: server.id,
        decodedRoot: decodedRoot,
      );
      if (!lookup.hasRoot) {
        return McpServerConfigDiagnosis(
          serverId: server.id,
          missing: server.enabled,
        );
      }
      final map = lookup.entry;
      if (!server.enabled) {
        if (!lookup.entryPresent) {
          return McpServerConfigDiagnosis(serverId: server.id, missing: false);
        }
        return McpServerConfigDiagnosis(
          serverId: server.id,
          missing: false,
          diffs: [
            McpClientFieldDiff(
              serverId: server.id,
              field: 'enabled',
              expected: 'false',
              actual: 'true',
            ),
          ],
        );
      }
      if (map == null) {
        return McpServerConfigDiagnosis(serverId: server.id, missing: true);
      }
      return McpServerConfigDiagnosis(
        serverId: server.id,
        missing: false,
        diffs: _cursorFieldDiffs(
          server,
          map,
          expectedHeaders: expectedHeaders,
        ),
      );
    } on FormatException {
      rethrow;
    } catch (_) {
      return McpServerConfigDiagnosis(serverId: server.id, missing: true);
    }
  }

  static List<McpClientFieldDiff> _cursorFieldDiffs(
    McpServerEntry server,
    Map<String, dynamic> entry, {
    Map<String, String> expectedHeaders = const {},
  }) {
    final diffs = <McpClientFieldDiff>[];
    switch (server.transport) {
      case McpTransport.http:
        final expectedUrl = server.url ?? '';
        final actualUrl = entry['url']?.toString();
        if (actualUrl != expectedUrl) {
          diffs.add(
            McpClientFieldDiff(
              serverId: server.id,
              field: 'url',
              expected: expectedUrl,
              actual: actualUrl,
            ),
          );
        }
        final type = entry['type'];
        if (type != null && type.toString() != 'http') {
          diffs.add(
            McpClientFieldDiff(
              serverId: server.id,
              field: 'type',
              expected: 'http',
              actual: type.toString(),
            ),
          );
        }
        diffs.addAll(
          McpJsonConfigCodec.headerFieldDiffs(
            server.id,
            entry,
            expectedHeaders: expectedHeaders,
          ),
        );
      case McpTransport.stdio:
        diffs.addAll(McpJsonConfigCodec.stdioFieldDiffs(server, entry));
    }
    return diffs;
  }

  /// 诊断 Codex 配置中单个服务器是否与 Hub 期望一致。
  static McpServerConfigDiagnosis diagnoseCodexServer(
    String? existing, {
    required McpServerEntry server,
    Map<String, String> expectedHeaders = const {},
  }) {
    if (existing == null || existing.trim().isEmpty) {
      return McpServerConfigDiagnosis(serverId: server.id, missing: true);
    }
    final table = _extractCodexServerTable(existing, server.id);
    if (table == null) {
      return McpServerConfigDiagnosis(serverId: server.id, missing: true);
    }
    return McpServerConfigDiagnosis(
      serverId: server.id,
      missing: false,
      diffs: _codexFieldDiffs(
        server,
        table,
        expectedHeaders: expectedHeaders,
      ),
    );
  }

  static List<McpClientFieldDiff> _codexFieldDiffs(
    McpServerEntry server,
    _CodexServerTable table, {
    Map<String, String> expectedHeaders = const {},
  }) {
    final diffs = <McpClientFieldDiff>[];
    final actualEnabled = table.enabled ?? true;
    if (actualEnabled != server.enabled) {
      diffs.add(
        McpClientFieldDiff(
          serverId: server.id,
          field: 'enabled',
          expected: '${server.enabled}',
          actual: '$actualEnabled',
        ),
      );
    }
    switch (server.transport) {
      case McpTransport.http:
        final expectedUrl = server.url ?? '';
        if (table.url != expectedUrl) {
          diffs.add(
            McpClientFieldDiff(
              serverId: server.id,
              field: 'url',
              expected: expectedUrl,
              actual: table.url,
            ),
          );
        }
        if (expectedHeaders.isNotEmpty &&
            !_mapEquals(table.httpHeaders, expectedHeaders)) {
          diffs.add(
            McpClientFieldDiff(
              serverId: server.id,
              field: 'http_headers',
              expected: _formatMap(expectedHeaders),
              actual: table.httpHeaders == null
                  ? null
                  : _formatMap(table.httpHeaders!),
            ),
          );
        }
      case McpTransport.stdio:
        final expectedCommand = server.command ?? '';
        if (table.command != expectedCommand) {
          diffs.add(
            McpClientFieldDiff(
              serverId: server.id,
              field: 'command',
              expected: expectedCommand,
              actual: table.command,
            ),
          );
        }
        if (!_listEquals(table.args, server.args)) {
          diffs.add(
            McpClientFieldDiff(
              serverId: server.id,
              field: 'args',
              expected: _formatList(server.args),
              actual: table.args == null ? null : _formatList(table.args!),
            ),
          );
        }
        final expectedCwd =
            (server.cwd != null && server.cwd!.isNotEmpty) ? server.cwd : null;
        final actualCwd =
            (table.cwd != null && table.cwd!.isNotEmpty) ? table.cwd : null;
        if (actualCwd != expectedCwd) {
          diffs.add(
            McpClientFieldDiff(
              serverId: server.id,
              field: 'cwd',
              expected: expectedCwd,
              actual: actualCwd,
            ),
          );
        }
        if (!_mapEquals(table.env, server.env)) {
          diffs.add(
            McpClientFieldDiff(
              serverId: server.id,
              field: 'env',
              expected: _formatMap(server.env),
              actual: table.env == null ? null : _formatMap(table.env!),
            ),
          );
        }
    }
    return diffs;
  }

  static bool isCursorServerConfigured(
    String? existing, {
    required McpServerEntry server,
    Map<String, String> expectedHeaders = const {},
  }) {
    try {
      return diagnoseCursorServer(
        existing,
        server: server,
        expectedHeaders: expectedHeaders,
      ).isAligned;
    } catch (_) {
      return false;
    }
  }

  static bool isCodexServerConfigured(
    String? existing, {
    required McpServerEntry server,
    Map<String, String> expectedHeaders = const {},
  }) {
    return diagnoseCodexServer(
      existing,
      server: server,
      expectedHeaders: expectedHeaders,
    ).isAligned;
  }

  /// Codex 已在最新 Schema 中移除 `rmcp_client`；保留此方法仅作兼容。
  @Deprecated('Codex removed rmcp_client feature flag')
  static bool hasCodexRmcpClient(String? existing) {
    if (existing == null || existing.trim().isEmpty) return false;
    return RegExp(
      r'^\s*rmcp_client\s*=\s*true\s*$',
      multiLine: true,
    ).hasMatch(existing);
  }

  /// 解析 JSON / JSONC（剔除字符串外的 `//`、`/* ... */` 注释与尾逗号）。
  static Object? decodeJsonc(String raw) {
    final cleaned = _stripJsoncCommentsAndTrailingCommas(raw);
    return jsonDecode(cleaned);
  }

  static String _stripJsoncCommentsAndTrailingCommas(String raw) {
    final withoutComments = StringBuffer();
    var inString = false;
    var escaped = false;
    var i = 0;
    while (i < raw.length) {
      final ch = raw[i];
      if (inString) {
        withoutComments.write(ch);
        if (escaped) {
          escaped = false;
        } else if (ch == r'\') {
          escaped = true;
        } else if (ch == '"') {
          inString = false;
        }
        i += 1;
        continue;
      }
      if (ch == '"') {
        inString = true;
        withoutComments.write(ch);
        i += 1;
        continue;
      }
      if (ch == '/' && i + 1 < raw.length) {
        final next = raw[i + 1];
        if (next == '/') {
          i += 2;
          while (i < raw.length && raw[i] != '\n' && raw[i] != '\r') {
            i += 1;
          }
          continue;
        }
        if (next == '*') {
          i += 2;
          while (i + 1 < raw.length && !(raw[i] == '*' && raw[i + 1] == '/')) {
            i += 1;
          }
          i = (i + 1 < raw.length) ? i + 2 : raw.length;
          continue;
        }
      }
      withoutComments.write(ch);
      i += 1;
    }

    final src = withoutComments.toString();
    final out = StringBuffer();
    inString = false;
    escaped = false;
    for (var j = 0; j < src.length; j += 1) {
      final ch = src[j];
      if (inString) {
        out.write(ch);
        if (escaped) {
          escaped = false;
        } else if (ch == r'\') {
          escaped = true;
        } else if (ch == '"') {
          inString = false;
        }
        continue;
      }
      if (ch == '"') {
        inString = true;
        out.write(ch);
        continue;
      }
      if (ch == ',') {
        var k = j + 1;
        while (k < src.length && _isJsonWhitespace(src.codeUnitAt(k))) {
          k += 1;
        }
        if (k < src.length && (src[k] == '}' || src[k] == ']')) {
          continue;
        }
      }
      out.write(ch);
    }
    return out.toString();
  }

  static bool _isJsonWhitespace(int codeUnit) =>
      codeUnit == 0x20 ||
      codeUnit == 0x09 ||
      codeUnit == 0x0A ||
      codeUnit == 0x0D;

  /// 合并 [servers] 到 OpenCode `opencode.json` / `opencode.jsonc` 的 `mcp.servers.<name>`。
  ///
  /// 现行 OpenCode（2.x Schema `https://opencode.ai/config.json`）将服务器放在
  /// `mcp.servers.<name>` 下，停用使用 `disabled: true`（不允许旧版 `enabled`）；
  /// 若发现旧版扁平 `mcp.<name>`，会自动迁移到 `mcp.servers` 并清理旧字段。
  ///
  /// 环境变量处理：
  /// - 整值占位符 `${env:NAME}` → `{env:NAME}`（留给 OpenCode 运行时展开，适合密钥）
  /// - 嵌在路径等字符串中的占位符会用 [environment] 立即展开，避免 Windows
  ///   反斜杠在 OpenCode 文本替换后破坏 JSON（例如 `\Users`）
  static String upsertOpenCodeJsonc(
    String? existing, {
    required List<McpServerEntry> servers,
    Set<String> managedIds = const {},
    Set<String> removeIds = const {},
    Map<String, String> environment = const {},
    Map<String, Map<String, String>> extraHeadersByServerId = const {},
  }) => OpenCodeJsoncEditor.upsert(
    existing,
    servers: servers,
    managedIds: managedIds,
    removeIds: removeIds,
    environment: environment,
    extraHeadersByServerId: extraHeadersByServerId,
  );

  static String upsertOpenCodeJson(
    String? existing, {
    required List<McpServerEntry> servers,
    Set<String> managedIds = const {},
    Set<String> removeIds = const {},
    Map<String, String> environment = const {},
    Map<String, Map<String, String>> extraHeadersByServerId = const {},
    bool preserveComments = false,
  }) {
    if (preserveComments) {
      return OpenCodeJsoncEditor.upsert(
        existing,
        servers: servers,
        managedIds: managedIds,
        removeIds: removeIds,
        environment: environment,
        extraHeadersByServerId: extraHeadersByServerId,
      );
    }
    Map<String, dynamic> root;
    if (existing == null || existing.trim().isEmpty) {
      root = {};
    } else {
      final decoded = decodeJsonc(existing);
      if (decoded is! Map<String, dynamic>) {
        throw const FormatException('OpenCode opencode.json 根节点必须是对象');
      }
      root = Map<String, dynamic>.from(decoded);
    }

    final mcp = root['mcp'];
    final mcpMap = mcp is Map
        ? Map<String, dynamic>.from(mcp.map((k, v) => MapEntry(k.toString(), v)))
        : <String, dynamic>{};

    final existingServers = mcpMap['servers'];
    final serversMap = existingServers is Map
        ? Map<String, dynamic>.from(
            existingServers.map((k, v) => MapEntry(k.toString(), v)),
          )
        : <String, dynamic>{};

    _migrateLegacyOpenCodeFlatServers(mcpMap, serversMap);

    final targetLowers = {...managedIds, ...removeIds}
        .map((e) => e.toLowerCase())
        .toSet();
    serversMap.removeWhere((k, _) => targetLowers.contains(k.toLowerCase()));
    mcpMap.removeWhere(
      (k, v) =>
          k != 'servers' &&
          k != 'timeout' &&
          targetLowers.contains(k.toLowerCase()) &&
          _isOpenCodeServerEntry(v),
    );

    for (final server in servers) {
      serversMap[server.id] = _openCodeEntry(
        server,
        environment: environment,
        extraHeaders: extraHeadersByServerId[server.id] ?? const {},
      );
    }

    mcpMap['servers'] = serversMap;
    root['mcp'] = mcpMap;
    return const JsonEncoder.withIndent('  ').convert(root);
  }

  /// 把旧版扁平 `mcp.<name>` 迁移到 `mcp.servers.<name>`，按大小写不敏感去重并把 `enabled` 规范为 `disabled`。
  static void _migrateLegacyOpenCodeFlatServers(
    Map<String, dynamic> mcpMap,
    Map<String, dynamic> serversMap,
  ) {
    final flatKeys = <String>[];
    for (final entry in mcpMap.entries) {
      final key = entry.key;
      if (key == 'servers' || key == 'timeout') continue;
      if (_isOpenCodeServerEntry(entry.value)) {
        flatKeys.add(key);
      }
    }
    final existingLowers = serversMap.keys.map((k) => k.toLowerCase()).toSet();
    for (final key in flatKeys) {
      final rawValue = mcpMap.remove(key);
      if (rawValue is! Map) continue;
      if (!existingLowers.add(key.toLowerCase())) continue;
      final normalized = Map<String, dynamic>.from(
        rawValue.map((k, v) => MapEntry(k.toString(), v)),
      );
      final legacyEnabled = normalized.remove('enabled');
      if (legacyEnabled == false && !normalized.containsKey('disabled')) {
        normalized['disabled'] = true;
      }
      serversMap[key] = normalized;
    }
  }

  /// 读取端兼容聚合：合并 `mcp.servers.<name>` 与旧版扁平 `mcp.<name>`（优先 `mcp.servers`，大小写不敏感去重）。
  static Map<String, dynamic> _collectOpenCodeServersMap(
    Map<String, dynamic> mcpMap,
  ) {
    final result = <String, dynamic>{};
    final seenLowers = <String>{};
    final nested = mcpMap['servers'];
    if (nested is Map) {
      for (final entry in nested.entries) {
        final key = entry.key.toString();
        if (key.isEmpty || !seenLowers.add(key.toLowerCase())) continue;
        result[key] = entry.value;
      }
    }
    for (final entry in mcpMap.entries) {
      final key = entry.key;
      if (key == 'servers' || key == 'timeout') continue;
      if (!_isOpenCodeServerEntry(entry.value)) continue;
      if (!seenLowers.add(key.toLowerCase())) continue;
      result[key] = entry.value;
    }
    return result;
  }

  static bool _isOpenCodeServerEntry(Object? value) {
    if (value is! Map) return false;
    final type = value['type']?.toString();
    return type == 'local' || type == 'remote';
  }

  static Map<String, dynamic> buildOpenCodeServerEntry(
    McpServerEntry server, {
    Map<String, String> environment = const {},
    Map<String, String> extraHeaders = const {},
  }) => _openCodeEntry(
    server,
    environment: environment,
    extraHeaders: extraHeaders,
  );

  static Map<String, dynamic> _openCodeEntry(
    McpServerEntry server, {
    Map<String, String> environment = const {},
    Map<String, String> extraHeaders = const {},
  }) {
    String map(String value) =>
        _toOpenCodeString(value, environment: environment);
    return switch (server.transport) {
      McpTransport.http => {
          'type': 'remote',
          'url': map(server.url ?? ''),
          if (extraHeaders.isNotEmpty)
            'headers': {
              for (final e in extraHeaders.entries) e.key: map(e.value),
            },
          if (!server.enabled) 'disabled': true,
        },
      McpTransport.stdio => {
          'type': 'local',
          'command': [
            if (server.command != null && server.command!.isNotEmpty)
              map(server.command!),
            ...server.args.map(map),
          ],
          if (server.env.isNotEmpty)
            'environment': {
              for (final e in server.env.entries) e.key: map(e.value),
            },
          if (server.cwd != null && server.cwd!.isNotEmpty)
            'cwd': map(server.cwd!),
          if (!server.enabled) 'disabled': true,
        },
    };
  }

  /// 将 Hub/Cursor 占位符转为 OpenCode 安全字符串。
  ///
  /// - 整值 `${env:NAME}` / `{env:NAME}` → 保留为 `{env:NAME}`
  /// - 内嵌占位符：用 [environment] 展开；缺失则抛错，避免写出非法 JSON 路径
  static String _toOpenCodeString(
    String value, {
    Map<String, String> environment = const {},
  }) {
    final whole = RegExp(r'^\$?\{env:([^}]+)\}$').firstMatch(value.trim());
    if (whole != null) {
      return '{env:${whole[1]}}';
    }

    return value.replaceAllMapped(
      RegExp(r'\$?\{env:([^}]+)\}'),
      (match) {
        final name = match[1]!;
        final resolved = environment[name];
        if (resolved == null) {
          throw StateError(
            'OpenCode 配置中的内嵌环境变量 $name 未设置，无法安全展开为路径',
          );
        }
        return resolved;
      },
    );
  }

  /// 诊断 OpenCode 配置中单个服务器是否与 Hub 期望一致。
  static McpServerConfigDiagnosis diagnoseOpenCodeServer(
    String? existing, {
    required McpServerEntry server,
    Map<String, String> environment = const {},
    Map<String, String> expectedHeaders = const {},
    Map<dynamic, dynamic>? decodedRoot,
  }) {
    if (decodedRoot == null && (existing == null || existing.trim().isEmpty)) {
      return McpServerConfigDiagnosis(serverId: server.id, missing: true);
    }
    try {
      final decoded = decodedRoot ?? decodeJsonc(existing!);
      if (decoded is! Map) {
        return McpServerConfigDiagnosis(serverId: server.id, missing: true);
      }
      final mcp = decoded['mcp'];
      if (mcp is! Map) {
        return McpServerConfigDiagnosis(serverId: server.id, missing: true);
      }
      final serversNode = mcp['servers'];
      final entry = serversNode is Map ? serversNode[server.id] : null;
      if (entry is! Map) {
        final legacyEntry = mcp[server.id];
        if (legacyEntry is Map) {
          return McpServerConfigDiagnosis(
            serverId: server.id,
            missing: false,
            diffs: [
              McpClientFieldDiff(
                serverId: server.id,
                field: 'location',
                expected: 'mcp.servers',
                actual: 'mcp (deprecated)',
              ),
            ],
          );
        }
        return McpServerConfigDiagnosis(serverId: server.id, missing: true);
      }
      final map = entry.map((k, v) => MapEntry(k.toString(), v));
      return McpServerConfigDiagnosis(
        serverId: server.id,
        missing: false,
        diffs: _openCodeFieldDiffs(
          server,
          map,
          environment: environment,
          expectedHeaders: expectedHeaders,
        ),
      );
    } on FormatException {
      rethrow;
    } on StateError catch (error) {
      return McpServerConfigDiagnosis(
        serverId: server.id,
        missing: false,
        diffs: [
          McpClientFieldDiff(
            serverId: server.id,
            field: 'environment',
            expected: 'resolved env variable',
            actual: error.message,
          ),
        ],
      );
    } catch (_) {
      return McpServerConfigDiagnosis(serverId: server.id, missing: true);
    }
  }

  static List<McpClientFieldDiff> _openCodeFieldDiffs(
    McpServerEntry server,
    Map<String, dynamic> entry, {
    Map<String, String> environment = const {},
    Map<String, String> expectedHeaders = const {},
  }) {
    final diffs = <McpClientFieldDiff>[];
    final actualEnabled = entry['disabled'] is bool
        ? !(entry['disabled'] as bool)
        : true;
    if (entry.containsKey('enabled')) {
      diffs.add(
        McpClientFieldDiff(
          serverId: server.id,
          field: 'disabled',
          expected: server.enabled ? 'omitted' : 'true',
          actual: 'legacy enabled=${entry['enabled']}',
        ),
      );
    } else if (actualEnabled != server.enabled) {
      diffs.add(
        McpClientFieldDiff(
          serverId: server.id,
          field: 'disabled',
          expected: '${!server.enabled}',
          actual: '${entry['disabled'] ?? false}',
        ),
      );
    }
    final type = entry['type']?.toString();
    String map(String value) =>
        _toOpenCodeString(value, environment: environment);
    switch (server.transport) {
      case McpTransport.http:
        if (type != 'remote') {
          diffs.add(
            McpClientFieldDiff(
              serverId: server.id,
              field: 'type',
              expected: 'remote',
              actual: type,
            ),
          );
        }
        final expectedUrl = map(server.url ?? '');
        final actualUrl = entry['url']?.toString();
        if (actualUrl != expectedUrl) {
          diffs.add(
            McpClientFieldDiff(
              serverId: server.id,
              field: 'url',
              expected: expectedUrl,
              actual: actualUrl,
            ),
          );
        }
        if (expectedHeaders.isNotEmpty) {
          final mappedExpected = {
            for (final e in expectedHeaders.entries) e.key: map(e.value),
          };
          final rawHeaders = entry['headers'];
          final actualHeaders =
              rawHeaders == null ? null : _asStringMap(rawHeaders);
          if (!_mapEquals(actualHeaders, mappedExpected)) {
            diffs.add(
              McpClientFieldDiff(
                serverId: server.id,
                field: 'headers',
                expected: _formatMap(mappedExpected),
                actual: actualHeaders == null
                    ? null
                    : _formatMap(actualHeaders),
              ),
            );
          }
        }
      case McpTransport.stdio:
        if (type != 'local') {
          diffs.add(
            McpClientFieldDiff(
              serverId: server.id,
              field: 'type',
              expected: 'local',
              actual: type,
            ),
          );
        }
        final expectedCommand = <String>[
          if (server.command != null && server.command!.isNotEmpty)
            map(server.command!),
          ...server.args.map(map),
        ];
        final actualCommand = _asStringList(entry['command']);
        if (!_listEquals(actualCommand, expectedCommand)) {
          diffs.add(
            McpClientFieldDiff(
              serverId: server.id,
              field: 'command',
              expected: _formatList(expectedCommand),
              actual: actualCommand == null ? null : _formatList(actualCommand),
            ),
          );
        }
        final expectedEnv = {
          for (final e in server.env.entries) e.key: map(e.value),
        };
        final actualEnv = _asStringMap(entry['environment']);
        if (!_mapEquals(actualEnv, expectedEnv)) {
          diffs.add(
            McpClientFieldDiff(
              serverId: server.id,
              field: 'environment',
              expected: _formatMap(expectedEnv),
              actual: actualEnv == null ? null : _formatMap(actualEnv),
            ),
          );
        }
        final expectedCwd = (server.cwd != null && server.cwd!.isNotEmpty)
            ? map(server.cwd!)
            : null;
        final actualCwdRaw = entry['cwd']?.toString();
        final actualCwd =
            (actualCwdRaw != null && actualCwdRaw.isNotEmpty) ? actualCwdRaw : null;
        if (actualCwd != expectedCwd) {
          diffs.add(
            McpClientFieldDiff(
              serverId: server.id,
              field: 'cwd',
              expected: expectedCwd,
              actual: actualCwd,
            ),
          );
        }
    }
    return diffs;
  }

  static bool isOpenCodeServerConfigured(
    String? existing, {
    required McpServerEntry server,
    Map<String, String> environment = const {},
    Map<String, String> expectedHeaders = const {},
  }) {
    try {
      return diagnoseOpenCodeServer(
        existing,
        server: server,
        environment: environment,
        expectedHeaders: expectedHeaders,
      ).isAligned;
    } catch (_) {
      return false;
    }
  }

  /// 合并 [servers] 到 Antigravity `mcp_config.json` 的 `mcpServers`。
  ///
  /// 与 Cursor 的差异：
  /// - 远程服务器必须写 `serverUrl`；Antigravity 明确不支持 `url` / `httpUrl`
  /// - 没有 `type` 字段，靠 `command` / `serverUrl` 区分传输方式
  /// - 停用的服务器保留条目并写 `disabled: true`，便于在 Customizations
  ///   面板里直接重新启用
  ///
  /// 未登记 / 已删除的条目只按 [managedIds] 与 [removeIds] 清理，其余原样保留。
  static String upsertAntigravityJson(
    String? existing, {
    required List<McpServerEntry> servers,
    Set<String> managedIds = const {},
    Set<String> removeIds = const {},
    Map<String, Map<String, String>> extraHeadersByServerId = const {},
  }) => McpJsonConfigCodec.upsertMcpServersJson(
    existing,
    formatErrorMessage: 'Antigravity mcp_config.json 根节点必须是对象',
    servers: servers,
    managedIds: managedIds,
    removeIds: removeIds,
    includeDisabled: true,
    entryBuilder: (server) => _antigravityEntry(
      server,
      extraHeaders: extraHeadersByServerId[server.id] ?? const {},
    ),
  );

  static Map<String, dynamic> _antigravityEntry(
    McpServerEntry server, {
    Map<String, String> extraHeaders = const {},
  }) => McpJsonConfigCodec.isHttp(server)
      ? McpJsonConfigCodec.buildHttpEntry(
          server,
          urlField: 'serverUrl',
          includeDisabledFlag: true,
          extraHeaders: extraHeaders,
        )
      : McpJsonConfigCodec.buildStdioFields(
          server,
          includeDisabledFlag: true,
        );

  /// 诊断 Antigravity 配置中单个服务器是否与 Hub 期望一致。
  static McpServerConfigDiagnosis diagnoseAntigravityServer(
    String? existing, {
    required McpServerEntry server,
    Map<String, String> expectedHeaders = const {},
    Map<dynamic, dynamic>? decodedRoot,
  }) {
    if (decodedRoot == null && (existing == null || existing.trim().isEmpty)) {
      return McpServerConfigDiagnosis(serverId: server.id, missing: true);
    }
    try {
      final lookup = McpJsonConfigCodec.lookupServerEntry(
        existing,
        serverId: server.id,
        decodedRoot: decodedRoot,
      );
      if (!lookup.hasRoot || lookup.entry == null) {
        return McpServerConfigDiagnosis(serverId: server.id, missing: true);
      }
      return McpServerConfigDiagnosis(
        serverId: server.id,
        missing: false,
        diffs: _antigravityFieldDiffs(
          server,
          lookup.entry!,
          expectedHeaders: expectedHeaders,
        ),
      );
    } on FormatException {
      rethrow;
    } catch (_) {
      return McpServerConfigDiagnosis(serverId: server.id, missing: true);
    }
  }

  static List<McpClientFieldDiff> _antigravityFieldDiffs(
    McpServerEntry server,
    Map<String, dynamic> entry, {
    Map<String, String> expectedHeaders = const {},
  }) {
    final diffs = <McpClientFieldDiff>[];
    final actualEnabled = entry['disabled'] != true;
    if (actualEnabled != server.enabled) {
      diffs.add(
        McpClientFieldDiff(
          serverId: server.id,
          field: 'enabled',
          expected: '${server.enabled}',
          actual: '$actualEnabled',
        ),
      );
    }
    switch (server.transport) {
      case McpTransport.http:
        final expectedUrl = server.url ?? '';
        final actualUrl = entry['serverUrl']?.toString();
        if (actualUrl != expectedUrl) {
          diffs.add(
            McpClientFieldDiff(
              serverId: server.id,
              field: 'serverUrl',
              expected: expectedUrl,
              actual: actualUrl,
            ),
          );
        }
        if (entry.containsKey('url') || entry.containsKey('httpUrl')) {
          diffs.add(
            McpClientFieldDiff(
              serverId: server.id,
              field: 'serverUrl',
              expected: expectedUrl,
              actual: 'legacy url / httpUrl (not supported by Antigravity)',
            ),
          );
        }
        diffs.addAll(
          McpJsonConfigCodec.headerFieldDiffs(
            server.id,
            entry,
            expectedHeaders: expectedHeaders,
          ),
        );
      case McpTransport.stdio:
        diffs.addAll(McpJsonConfigCodec.stdioFieldDiffs(server, entry));
    }
    return diffs;
  }

  static bool isAntigravityServerConfigured(
    String? existing, {
    required McpServerEntry server,
    Map<String, String> expectedHeaders = const {},
  }) {
    try {
      return diagnoseAntigravityServer(
        existing,
        server: server,
        expectedHeaders: expectedHeaders,
      ).isAligned;
    } catch (_) {
      return false;
    }
  }

  /// 读取 Codex 配置中单个 MCP 表（供反向导入）。
  static CodexServerTable? readCodexServerTable(String source, String id) =>
      _extractCodexServerTable(source, id);

  static void prepareOpenCodeMcpMap(Map<String, dynamic> mcpMap) {
    final collected = _collectOpenCodeServersMap(mcpMap);
    mcpMap
      ..clear()
      ..addAll(collected);
  }

  static bool isOpenCodeServerEntry(Object? value) =>
      _isOpenCodeServerEntry(value);

  static _CodexServerTable? _extractCodexServerTable(String source, String id) {
    final sections = CodexMcpTomlRewriter.scanTables(source);
    CodexTomlTableSection? primary;
    for (final section in sections) {
      if (!section.isArrayTable &&
          section.serverId == id &&
          section.suffixSegments.isEmpty) {
        primary = section;
        break;
      }
    }
    if (primary == null) return null;

    final entries = CodexMcpTomlRewriter.parseTableEntries(
      source.substring(primary.bodyStart, primary.bodyEnd),
    );
    final command = entries['command'] is String
        ? entries['command'] as String
        : null;
    final url = entries['url'] is String ? entries['url'] as String : null;
    final cwd = entries['cwd'] is String ? entries['cwd'] as String : null;
    final args = entries['args'] is List<String>
        ? entries['args'] as List<String>
        : null;
    final enabled = entries['enabled'] is bool
        ? entries['enabled'] as bool
        : null;

    Map<String, String>? env = _asTomlStringMap(entries['env']);
    for (final section in sections) {
      if (!section.isArrayTable &&
          section.serverId == id &&
          section.suffixSegments.length == 1 &&
          section.suffixSegments.first == 'env') {
        final subEntries = CodexMcpTomlRewriter.parseTableEntries(
          source.substring(section.bodyStart, section.bodyEnd),
        );
        final subMap = _asTomlStringMap(subEntries) ?? <String, String>{};
        env = {...?env, ...subMap};
      }
    }

    Map<String, String>? httpHeaders = _asTomlStringMap(
      entries['http_headers'],
    );
    for (final section in sections) {
      if (!section.isArrayTable &&
          section.serverId == id &&
          section.suffixSegments.length == 1 &&
          section.suffixSegments.first == 'http_headers') {
        final subEntries = CodexMcpTomlRewriter.parseTableEntries(
          source.substring(section.bodyStart, section.bodyEnd),
        );
        final subMap = _asTomlStringMap(subEntries);
        if (subMap != null) {
          httpHeaders = {...?httpHeaders, ...subMap};
        }
      }
    }

    return _CodexServerTable(
      command: command,
      url: url,
      cwd: cwd,
      args: args,
      env: env,
      httpHeaders: httpHeaders,
      enabled: enabled,
    );
  }

  static Map<String, String>? _asTomlStringMap(Object? raw) {
    if (raw is! Map) return null;
    final out = <String, String>{};
    for (final entry in raw.entries) {
      if (entry.value is String) {
        out[entry.key.toString()] = entry.value as String;
      }
    }
    return out;
  }

  static List<String>? _asStringList(Object? value) {
    if (value == null) return null;
    if (value is! List) return null;
    return value.map((e) => e.toString()).toList();
  }

  static Map<String, String>? _asStringMap(Object? value) {
    if (value == null) return null;
    if (value is! Map) return null;
    return value.map((k, v) => MapEntry(k.toString(), v.toString()));
  }

  static bool _listEquals(List<String>? actual, List<String> expected) {
    if (expected.isEmpty) {
      return actual == null || actual.isEmpty;
    }
    if (actual == null || actual.length != expected.length) return false;
    for (var i = 0; i < expected.length; i++) {
      if (actual[i] != expected[i]) return false;
    }
    return true;
  }

  static bool _mapEquals(Map<String, String>? actual, Map<String, String> expected) {
    if (expected.isEmpty) {
      return actual == null || actual.isEmpty;
    }
    if (actual == null || actual.length != expected.length) return false;
    for (final entry in expected.entries) {
      if (actual[entry.key] != entry.value) return false;
    }
    return true;
  }

  static String _formatList(List<String> values) =>
      '[${values.map((v) => jsonEncode(v)).join(', ')}]';

  static String _formatMap(Map<String, String> values) {
    final keys = values.keys.toList()..sort();
    return '{${keys.map((k) => '$k=${jsonEncode(values[k])}').join(', ')}}';
  }

  static String _stripDeprecatedCodexRmcpClient(String source) {
    if (source.isEmpty) return source;
    final lines = source.replaceAll('\r\n', '\n').split('\n');
    final featuresIndex = lines.indexWhere(
      (line) => line.trim() == '[features]',
    );
    if (featuresIndex == -1) return source;

    var sectionEnd = lines.length;
    for (var i = featuresIndex + 1; i < lines.length; i += 1) {
      if (lines[i].trimLeft().startsWith('[')) {
        sectionEnd = i;
        break;
      }
    }

    final rmcpLine = RegExp(
      r'^\s*rmcp_client\s*=\s*(true|false)\s*(?:#.*)?$',
    );
    var changed = false;
    for (var i = sectionEnd - 1; i > featuresIndex; i -= 1) {
      if (rmcpLine.hasMatch(lines[i])) {
        lines.removeAt(i);
        sectionEnd -= 1;
        changed = true;
      }
    }
    if (!changed) return source;

    final hasRemainingContent = lines
        .sublist(featuresIndex + 1, sectionEnd)
        .any((line) => line.trim().isNotEmpty);
    if (!hasRemainingContent) {
      lines.removeRange(featuresIndex, sectionEnd);
    }

    final joined = lines.join('\n').replaceAll(RegExp(r'\n{3,}'), '\n\n').trim();
    return joined.isEmpty ? '' : '$joined\n';
  }
}

class CodexServerTable {
  const CodexServerTable({
    this.command,
    this.url,
    this.cwd,
    this.args,
    this.env,
    this.httpHeaders,
    this.enabled,
  });

  final String? command;
  final String? url;
  final String? cwd;
  final List<String>? args;
  final Map<String, String>? env;
  final Map<String, String>? httpHeaders;
  final bool? enabled;
}

typedef _CodexServerTable = CodexServerTable;

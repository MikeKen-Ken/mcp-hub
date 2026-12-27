import 'dart:convert';

import '../models/mcp_server_entry.dart';
import '../models/mcp_transport.dart';

/// 单个 MCP 在客户端配置中的字段差异。
class McpClientFieldDiff {
  const McpClientFieldDiff({
    required this.serverId,
    required this.field,
    this.expected,
    this.actual,
  });

  final String serverId;
  final String field;
  final String? expected;
  final String? actual;

  /// 例如 `filesystem.command`
  String get label => '$serverId.$field';
}

/// 单个服务器相对客户端配置的诊断结果。
class McpServerConfigDiagnosis {
  const McpServerConfigDiagnosis({
    required this.serverId,
    required this.missing,
    this.diffs = const [],
  });

  final String serverId;
  final bool missing;
  final List<McpClientFieldDiff> diffs;

  bool get isAligned => !missing && diffs.isEmpty;
}

/// Shared JSON `mcpServers` codec for clients using top-level `mcpServers`
/// maps (Cursor and Antigravity), eliminating duplicated upsert, decode, and
/// stdio field-diff logic.
abstract final class McpJsonConfigCodec {
  static String upsertMcpServersJson(
    String? existing, {
    required String formatErrorMessage,
    required List<McpServerEntry> servers,
    required Set<String> managedIds,
    required Set<String> removeIds,
    required bool includeDisabled,
    required Map<String, dynamic> Function(McpServerEntry server) entryBuilder,
  }) {
    Map<String, dynamic> root;
    if (existing == null || existing.trim().isEmpty) {
      root = {};
    } else {
      final decoded = jsonDecode(existing);
      if (decoded is! Map<String, dynamic>) {
        throw FormatException(formatErrorMessage);
      }
      root = Map<String, dynamic>.from(decoded);
    }

    final existingServers = root['mcpServers'];
    final map = existingServers is Map
        ? Map<String, dynamic>.from(
            existingServers.map(
              (key, value) => MapEntry(key.toString(), value),
            ),
          )
        : <String, dynamic>{};

    final targetLowers = {...managedIds, ...removeIds}
        .map((e) => e.toLowerCase())
        .toSet();
    map.removeWhere((k, _) => targetLowers.contains(k.toLowerCase()));

    for (final server in servers) {
      if (!includeDisabled && !server.enabled) continue;
      map[server.id] = entryBuilder(server);
    }

    root['mcpServers'] = map;
    return const JsonEncoder.withIndent('  ').convert(root);
  }

  /// Extracts a single server entry from a JSON `mcpServers` object.
  static ({bool hasRoot, bool entryPresent, Map<String, dynamic>? entry})
  lookupServerEntry(
    String? existing, {
    required String serverId,
    Map<dynamic, dynamic>? decodedRoot,
  }) {
    if (decodedRoot == null && (existing == null || existing.trim().isEmpty)) {
      return (hasRoot: false, entryPresent: false, entry: null);
    }
    final decoded = decodedRoot ?? jsonDecode(existing!);
    if (decoded is! Map) {
      return (hasRoot: false, entryPresent: false, entry: null);
    }
    final servers = decoded['mcpServers'];
    if (servers is! Map) {
      return (hasRoot: false, entryPresent: false, entry: null);
    }
    final rawEntry = servers[serverId];
    if (rawEntry == null) {
      return (hasRoot: true, entryPresent: false, entry: null);
    }
    if (rawEntry is! Map) {
      return (hasRoot: true, entryPresent: true, entry: null);
    }
    return (
      hasRoot: true,
      entryPresent: true,
      entry: rawEntry.map((k, v) => MapEntry(k.toString(), v)),
    );
  }

  /// Shared stdio field diff for `command`, `args`, `env`, and `cwd`.
  static List<McpClientFieldDiff> stdioFieldDiffs(
    McpServerEntry server,
    Map<String, dynamic> entry,
  ) {
    final diffs = <McpClientFieldDiff>[];
    final expectedCommand = server.command ?? '';
    final actualCommand = entry['command']?.toString();
    if (actualCommand != expectedCommand) {
      diffs.add(
        McpClientFieldDiff(
          serverId: server.id,
          field: 'command',
          expected: expectedCommand,
          actual: actualCommand,
        ),
      );
    }
    final actualArgs = asStringList(entry['args']);
    if (!listEquals(actualArgs, server.args)) {
      diffs.add(
        McpClientFieldDiff(
          serverId: server.id,
          field: 'args',
          expected: formatList(server.args),
          actual: actualArgs == null ? null : formatList(actualArgs),
        ),
      );
    }
    final actualEnv = asStringMap(entry['env']);
    if (!mapEquals(actualEnv, server.env)) {
      diffs.add(
        McpClientFieldDiff(
          serverId: server.id,
          field: 'env',
          expected: formatMap(server.env),
          actual: actualEnv == null ? null : formatMap(actualEnv),
        ),
      );
    }
    final expectedCwd = (server.cwd != null && server.cwd!.isNotEmpty)
        ? server.cwd
        : null;
    final actualCwdRaw = entry['cwd']?.toString();
    final actualCwd = (actualCwdRaw != null && actualCwdRaw.isNotEmpty)
        ? actualCwdRaw
        : null;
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
    return diffs;
  }

  /// Diff for HTTP `headers` / `http_headers` when [expectedHeaders] is non-empty.
  static List<McpClientFieldDiff> headerFieldDiffs(
    String serverId,
    Map<String, dynamic> entry, {
    Map<String, String> expectedHeaders = const {},
    String fieldName = 'headers',
  }) {
    if (expectedHeaders.isEmpty) return const [];
    final raw = entry[fieldName];
    final actualHeaders = raw == null ? null : asStringMap(raw);
    if (mapEquals(actualHeaders, expectedHeaders)) {
      return const [];
    }
    return [
      McpClientFieldDiff(
        serverId: serverId,
        field: fieldName,
        expected: formatMap(expectedHeaders),
        actual: actualHeaders == null ? null : formatMap(actualHeaders),
      ),
    ];
  }

  static Map<String, dynamic> buildStdioFields(
    McpServerEntry server, {
    bool includeDisabledFlag = false,
  }) => {
    'command': server.command ?? '',
    if (server.args.isNotEmpty) 'args': server.args,
    if (server.env.isNotEmpty) 'env': server.env,
    if (server.cwd != null && server.cwd!.isNotEmpty) 'cwd': server.cwd,
    if (includeDisabledFlag && !server.enabled) 'disabled': true,
  };

  static Map<String, dynamic> buildHttpEntry(
    McpServerEntry server, {
    required String urlField,
    String? typeValue,
    bool includeDisabledFlag = false,
    Map<String, String> extraHeaders = const {},
  }) => {
    urlField: server.url ?? '',
    'type': ?typeValue,
    if (extraHeaders.isNotEmpty)
      'headers': Map<String, String>.from(extraHeaders),
    if (includeDisabledFlag && !server.enabled) 'disabled': true,
  };

  static bool isHttp(McpServerEntry server) =>
      server.transport == McpTransport.http;

  static List<String>? asStringList(Object? value) {
    if (value == null) return const [];
    if (value is! List) return null;
    return value.map((e) => e.toString()).toList();
  }

  static Map<String, String>? asStringMap(Object? value) {
    if (value == null) return const {};
    if (value is! Map) return null;
    return value.map((k, v) => MapEntry(k.toString(), v.toString()));
  }

  static bool listEquals(List<String>? a, List<String> b) {
    if (a == null || a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  static bool mapEquals(Map<String, String>? a, Map<String, String> b) {
    if (a == null || a.length != b.length) return false;
    for (final entry in b.entries) {
      if (a[entry.key] != entry.value) return false;
    }
    return true;
  }

  static String formatList(List<String> list) => jsonEncode(list);

  static String formatMap(Map<String, String> map) {
    final sorted = Map.fromEntries(
      map.entries.toList()..sort((a, b) => a.key.compareTo(b.key)),
    );
    return jsonEncode(sorted);
  }
}

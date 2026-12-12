/// 处理 Codex `config.toml` 中 `[mcp_servers.<id>]` 及其嵌套表。
///
/// Hub 重写父表时必须清掉同 id 的全部嵌套表（含 `.tools.*`），
/// 否则 Codex 会把无 `command`/`url` 的孤儿表判为 invalid transport。
/// 审批类嵌套表在仍托管该服务器时保留，并把表头 id 改成 Hub 规范名。
abstract final class CodexMcpTomlRewriter {
  static final _tableHeader = RegExp(r'^\[([^\]]+)\]\s*$', multiLine: true);

  /// 去掉 [id]（大小写不敏感）下所有 `mcp_servers` 表。
  /// [keepNested] 为 true 时返回非 `.env` 嵌套表，表头改为 [canonicalId]。
  static ({String text, String nested}) stripServerTables(
    String source,
    String id, {
    required bool keepNested,
    required String canonicalId,
  }) {
    final matches = _tableHeader.allMatches(source).toList();
    if (matches.isEmpty) {
      return (text: source, nested: '');
    }

    final kept = StringBuffer();
    final nested = StringBuffer();
    var wrotePreamble = false;

    for (var i = 0; i < matches.length; i++) {
      final match = matches[i];
      if (!wrotePreamble) {
        kept.write(source.substring(0, match.start));
        wrotePreamble = true;
      }
      final end = i + 1 < matches.length ? matches[i + 1].start : source.length;
      final chunk = source.substring(match.start, end);
      final parsed = _parseMcpServersTable(match.group(1)!);
      if (parsed == null || !_sameServerId(parsed.serverId, id)) {
        kept.write(chunk);
        continue;
      }
      if (parsed.suffix == null || _isEnvSuffix(parsed.suffix!)) {
        continue;
      }
      if (keepNested) {
        nested.write(_rewriteNestedHeader(chunk, canonicalId, parsed.suffix!));
      }
    }

    return (
      text: _collapseBlankLines(kept.toString()),
      nested: nested.toString().trimRight(),
    );
  }

  static String _parseTomlKeyToken(String token) {
    final trimmed = token.trim();
    if (trimmed.length >= 2 &&
        trimmed.startsWith('"') &&
        trimmed.endsWith('"')) {
      return trimmed
          .substring(1, trimmed.length - 1)
          .replaceAll(r'\"', '"')
          .replaceAll(r'\\', r'\');
    }
    if (trimmed.length >= 2 &&
        trimmed.startsWith("'") &&
        trimmed.endsWith("'")) {
      return trimmed.substring(1, trimmed.length - 1);
    }
    return trimmed;
  }

  static String _formatTomlKey(String key) {
    if (RegExp(r'^[A-Za-z0-9_-]+$').hasMatch(key)) return key;
    final escaped = key.replaceAll(r'\', r'\\').replaceAll('"', r'\"');
    return '"$escaped"';
  }

  static ({String serverId, String? suffix})? _parseMcpServersTable(
    String tableName,
  ) {
    final parts = _splitTomlTablePath(tableName);
    if (parts == null || parts.length < 2) return null;
    if (parts[0].toLowerCase() != 'mcp_servers') return null;
    final serverId = _parseTomlKeyToken(parts[1]);
    if (serverId.isEmpty) return null;
    final suffix = parts.length == 2
        ? null
        : parts.sublist(2).map(_parseTomlKeyToken).join('.');
    return (serverId: serverId, suffix: suffix);
  }

  static List<String>? _splitTomlTablePath(String tableName) {
    final parts = <String>[];
    final current = StringBuffer();
    var inDouble = false;
    var inSingle = false;
    var escaped = false;

    for (var i = 0; i < tableName.length; i++) {
      final ch = tableName[i];
      if (escaped) {
        current.write(ch);
        escaped = false;
        continue;
      }
      if (inDouble) {
        current.write(ch);
        if (ch == r'\') {
          escaped = true;
        } else if (ch == '"') {
          inDouble = false;
        }
        continue;
      }
      if (inSingle) {
        current.write(ch);
        if (ch == "'") {
          inSingle = false;
        }
        continue;
      }
      if (ch == '"') {
        inDouble = true;
        current.write(ch);
      } else if (ch == "'") {
        inSingle = true;
        current.write(ch);
      } else if (ch == '.') {
        parts.add(current.toString());
        current.clear();
      } else {
        current.write(ch);
      }
    }
    if (inDouble || inSingle) return null;
    parts.add(current.toString());
    return parts;
  }

  static bool _sameServerId(String left, String right) =>
      left.toLowerCase() == right.toLowerCase();

  static bool _isEnvSuffix(String suffix) =>
      suffix == 'env' || suffix.startsWith('env.');

  static String _rewriteNestedHeader(
    String chunk,
    String canonicalId,
    String suffix,
  ) {
    final newline = chunk.indexOf('\n');
    final formattedId = _formatTomlKey(canonicalId);
    final formattedSuffix = suffix
        .split('.')
        .map(_formatTomlKey)
        .join('.');
    final header = '[mcp_servers.$formattedId.$formattedSuffix]';
    if (newline < 0) return '$header\n';
    return '$header${chunk.substring(newline)}';
  }

  static String _collapseBlankLines(String source) =>
      source.replaceAll(RegExp(r'\n{3,}'), '\n\n');
}

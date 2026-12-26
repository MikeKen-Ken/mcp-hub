/// 处理 Codex `config.toml` 中 `[mcp_servers.<id>]` 及其嵌套表。
///
/// Hub 重写父表时必须清掉同 id 的全部嵌套表（含 `.tools.*`），
/// 否则 Codex 会把无 `command`/`url` 的孤儿表判为 invalid transport。
/// 审批类嵌套表在仍托管该服务器时保留，并把表头 id 改成 Hub 规范名。
abstract final class CodexMcpTomlRewriter {
  /// 去掉 [id]（大小写不敏感）下所有 `mcp_servers` 表。
  /// [keepNested] 为 true 时返回非 `.env` 嵌套表，表头改为 [canonicalId]。
  static ({String text, String nested}) stripServerTables(
    String source,
    String id, {
    required bool keepNested,
    required String canonicalId,
  }) {
    final headers = _findTableHeaders(source);
    if (headers.isEmpty) {
      return (text: source, nested: '');
    }

    final kept = StringBuffer();
    final nested = StringBuffer();
    var wrotePreamble = false;

    for (var i = 0; i < headers.length; i++) {
      final header = headers[i];
      if (!wrotePreamble) {
        kept.write(source.substring(0, header.start));
        wrotePreamble = true;
      }
      final end = i + 1 < headers.length ? headers[i + 1].start : source.length;
      final chunk = source.substring(header.start, end);
      if (header.isArrayTable) {
        kept.write(chunk);
        continue;
      }
      final parsed = _parseMcpServersTable(header.tableName);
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

  /// Line-based TOML table scanner that respects multiline strings, quoted keys
  /// containing `]`, balanced `[`/`]` vs `[[`/`]]`, and trailing `[ \t]*(?:#.*)?`.
  static List<({int start, bool isArrayTable, String tableName})>
  _findTableHeaders(String source) {
    final headers = <({int start, bool isArrayTable, String tableName})>[];
    var inMultiDouble = false;
    var inMultiSingle = false;
    var lineStart = 0;

    while (lineStart < source.length) {
      final nl = source.indexOf('\n', lineStart);
      final lineEnd = nl < 0 ? source.length : nl;
      var line = source.substring(lineStart, lineEnd);
      if (line.endsWith('\r')) {
        line = line.substring(0, line.length - 1);
      }

      if (!inMultiDouble && !inMultiSingle && line.startsWith('[')) {
        final parsed = _parseHeaderLine(line);
        if (parsed != null) {
          headers.add((
            start: lineStart,
            isArrayTable: parsed.isArrayTable,
            tableName: parsed.tableName,
          ));
          lineStart = nl < 0 ? source.length : nl + 1;
          continue;
        }
      }

      // Advance multiline string state outside header lines.
      var inDouble = false;
      var inSingle = false;
      var escaped = false;
      for (var i = 0; i < line.length; i++) {
        final ch = line[i];
        if (inMultiDouble) {
          if (escaped) {
            escaped = false;
          } else if (ch == r'\') {
            escaped = true;
          } else if (line.startsWith('"""', i)) {
            inMultiDouble = false;
            i += 2;
          }
          continue;
        }
        if (inMultiSingle) {
          if (line.startsWith("'''", i)) {
            inMultiSingle = false;
            i += 2;
          }
          continue;
        }
        if (inDouble) {
          if (escaped) {
            escaped = false;
          } else if (ch == r'\') {
            escaped = true;
          } else if (ch == '"') {
            inDouble = false;
          }
          continue;
        }
        if (inSingle) {
          if (ch == "'") inSingle = false;
          continue;
        }
        if (ch == '#') break;
        if (line.startsWith('"""', i)) {
          inMultiDouble = true;
          i += 2;
        } else if (line.startsWith("'''", i)) {
          inMultiSingle = true;
          i += 2;
        } else if (ch == '"') {
          inDouble = true;
        } else if (ch == "'") {
          inSingle = true;
        }
      }

      lineStart = nl < 0 ? source.length : nl + 1;
    }
    return headers;
  }

  static ({bool isArrayTable, String tableName})? _parseHeaderLine(
    String line,
  ) {
    final isArray = line.startsWith('[[');
    final openLen = isArray ? 2 : 1;
    var inDouble = false;
    var inSingle = false;
    var escaped = false;

    for (var i = openLen; i < line.length; i++) {
      final ch = line[i];
      if (inDouble) {
        if (escaped) {
          escaped = false;
        } else if (ch == r'\') {
          escaped = true;
        } else if (ch == '"') {
          inDouble = false;
        }
        continue;
      }
      if (inSingle) {
        if (ch == "'") inSingle = false;
        continue;
      }
      if (ch == '"') {
        inDouble = true;
      } else if (ch == "'") {
        inSingle = true;
      } else if (ch == ']') {
        if (isArray) {
          if (i + 1 >= line.length || line[i + 1] != ']') return null;
        } else if (i + 1 < line.length && line[i + 1] == ']') {
          return null;
        }
        final tail = line.substring(i + openLen);
        if (!RegExp(r'^[ \t]*(?:#.*)?$').hasMatch(tail)) return null;
        final tableName = line.substring(openLen, i).trim();
        if (tableName.isEmpty) return null;
        return (isArrayTable: isArray, tableName: tableName);
      }
    }
    return null;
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

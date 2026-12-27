/// Parsed TOML table section returned by [CodexMcpTomlRewriter.scanTables].
class CodexTomlTableSection {
  const CodexTomlTableSection({
    required this.headerStart,
    required this.headerEnd,
    required this.bodyStart,
    required this.bodyEnd,
    required this.isArrayTable,
    required this.tableName,
    this.serverId,
    this.suffixSegments = const [],
  });

  final int headerStart;
  final int headerEnd;
  final int bodyStart;
  final int bodyEnd;
  final bool isArrayTable;
  final String tableName;
  final String? serverId;
  final List<String> suffixSegments;

  String? get suffix =>
      suffixSegments.isEmpty ? null : suffixSegments.join('.');
}

/// 处理 Codex `config.toml` 中 `[mcp_servers.<id>]` 及其嵌套表，并提供统一的
/// TOML 表扫描、键/值解析与字符串转义能力。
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
    final headers = scanTables(source);
    if (headers.isEmpty) {
      return (text: source, nested: '');
    }

    final kept = StringBuffer();
    final nested = StringBuffer();
    var wrotePreamble = false;

    for (var i = 0; i < headers.length; i++) {
      final header = headers[i];
      if (!wrotePreamble) {
        kept.write(source.substring(0, header.headerStart));
        wrotePreamble = true;
      }
      final end = header.bodyEnd;
      final chunk = source.substring(header.headerStart, end);
      if (header.isArrayTable ||
          header.serverId == null ||
          !_sameServerId(header.serverId!, id)) {
        kept.write(chunk);
        continue;
      }
      if (header.suffixSegments.isEmpty ||
          _isEnvSuffix(header.suffixSegments)) {
        continue;
      }
      if (keepNested) {
        nested.write(
          _rewriteNestedHeader(chunk, canonicalId, header.suffixSegments),
        );
      }
    }

    return (
      text: _collapseBlankLines(kept.toString()),
      nested: nested.toString().trimRight(),
    );
  }

  /// Unified TOML table scanner supporting indented headers (`^\s*\[`),
  /// dotted/quoted keys (`[mcp_servers."a.b".tools."bar.baz"]`),
  /// single-quoted literal keys, inline comments, multiline strings, and
  /// multiline arrays/inline-tables.
  static List<CodexTomlTableSection> scanTables(String source) {
    final rawHeaders = <({
      int headerStart,
      int headerEnd,
      int bodyStart,
      bool isArrayTable,
      String tableName,
      String? serverId,
      List<String> suffixSegments,
    })>[];
    var inMultiDouble = false;
    var inMultiSingle = false;
    var bracketDepth = 0;
    var braceDepth = 0;
    var lineStart = 0;

    while (lineStart < source.length) {
      final nl = source.indexOf('\n', lineStart);
      final lineEnd = nl < 0 ? source.length : nl;
      final bodyStart = nl < 0 ? source.length : nl + 1;
      var line = source.substring(lineStart, lineEnd);
      if (line.endsWith('\r')) {
        line = line.substring(0, line.length - 1);
      }

      if (!inMultiDouble &&
          !inMultiSingle &&
          bracketDepth == 0 &&
          braceDepth == 0) {
        final trimmedLeft = line.trimLeft();
        if (trimmedLeft.startsWith('[')) {
          final parsed = _parseHeaderLine(trimmedLeft);
          if (parsed != null) {
            final serverParsed = parsed.isArrayTable
                ? null
                : _parseMcpServersTable(parsed.tableName);
            rawHeaders.add((
              headerStart: lineStart,
              headerEnd: lineEnd,
              bodyStart: bodyStart,
              isArrayTable: parsed.isArrayTable,
              tableName: parsed.tableName,
              serverId: serverParsed?.serverId,
              suffixSegments: serverParsed?.suffixSegments ?? const [],
            ));
            lineStart = bodyStart;
            continue;
          }
        }
      }

      // Advance multiline string & multiline array/inline-table state.
      var inDouble = false;
      var inSingle = false;
      var escaped = false;
      var sawAssignOnLine = bracketDepth > 0 || braceDepth > 0;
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
        } else if (ch == '=') {
          sawAssignOnLine = true;
        } else if (sawAssignOnLine) {
          if (ch == '[') {
            bracketDepth++;
          } else if (ch == ']' && bracketDepth > 0) {
            bracketDepth--;
          } else if (ch == '{') {
            braceDepth++;
          } else if (ch == '}' && braceDepth > 0) {
            braceDepth--;
          }
        }
      }

      lineStart = bodyStart;
    }

    final sections = <CodexTomlTableSection>[];
    for (var i = 0; i < rawHeaders.length; i++) {
      final h = rawHeaders[i];
      final bodyEnd =
          i + 1 < rawHeaders.length ? rawHeaders[i + 1].headerStart : source.length;
      sections.add(
        CodexTomlTableSection(
          headerStart: h.headerStart,
          headerEnd: h.headerEnd,
          bodyStart: h.bodyStart,
          bodyEnd: bodyEnd,
          isArrayTable: h.isArrayTable,
          tableName: h.tableName,
          serverId: h.serverId,
          suffixSegments: h.suffixSegments,
        ),
      );
    }
    return sections;
  }

  /// Parses key-value assignments inside a TOML table body (excluding headers).
  /// Supports bare/quoted/dotted keys, basic strings with full escapes,
  /// single-quoted literal strings (no escaping), multiline strings, arrays
  /// containing `]` inside strings, inline tables, and booleans.
  static Map<String, Object?> parseTableEntries(String body) {
    final result = <String, Object?>{};
    final parser = _TomlBodyParser(body);
    while (!parser.isAtEnd) {
      parser.skipTrivia();
      if (parser.isAtEnd) break;
      final keyPath = parser.readKeyPath();
      if (keyPath == null || keyPath.isEmpty) {
        parser.skipToNextLine();
        continue;
      }
      parser.skipHorizontalWs();
      if (!parser.consumeChar('=')) {
        parser.skipToNextLine();
        continue;
      }
      parser.skipHorizontalWs();
      final value = parser.readValue();
      if (value != _TomlBodyParser.unparsedValue) {
        _assignKeyPath(result, keyPath, value);
      }
      parser.skipToNextLine();
    }
    return result;
  }

  static void _assignKeyPath(
    Map<String, Object?> root,
    List<String> keyPath,
    Object? value,
  ) {
    if (keyPath.length == 1) {
      root[keyPath.first] = value;
      return;
    }
    var target = root;
    for (var i = 0; i < keyPath.length - 1; i++) {
      final seg = keyPath[i];
      final existing = target[seg];
      if (existing is Map<String, Object?>) {
        target = existing;
      } else if (existing == null) {
        final next = <String, Object?>{};
        target[seg] = next;
        target = next;
      } else {
        return;
      }
    }
    target[keyPath.last] = value;
  }

  static String formatTomlKey(String key) {
    if (RegExp(r'^[A-Za-z0-9_-]+$').hasMatch(key)) return key;
    return '"${escapeTomlString(key)}"';
  }

  static String escapeTomlString(String value) {
    final buf = StringBuffer();
    for (final unit in value.codeUnits) {
      switch (unit) {
        case 0x5C:
          buf.write(r'\\');
        case 0x22:
          buf.write(r'\"');
        case 0x08:
          buf.write(r'\b');
        case 0x09:
          buf.write(r'\t');
        case 0x0A:
          buf.write(r'\n');
        case 0x0C:
          buf.write(r'\f');
        case 0x0D:
          buf.write(r'\r');
        default:
          if (unit < 0x20 || unit == 0x7F) {
            buf.write(r'\u');
            buf.write(unit.toRadixString(16).toUpperCase().padLeft(4, '0'));
          } else {
            buf.writeCharCode(unit);
          }
      }
    }
    return buf.toString();
  }

  static String unescapeTomlString(String value) => value.replaceAllMapped(
    RegExp(r'\\(?:([\\"bfrnt])|u([0-9a-fA-F]{4})|U([0-9a-fA-F]{8}))'),
    (m) {
      final short = m.group(1);
      if (short != null) {
        return switch (short) {
          r'\' => r'\',
          '"' => '"',
          'b' => '\b',
          'f' => '\f',
          'r' => '\r',
          'n' => '\n',
          't' => '\t',
          _ => m.group(0)!,
        };
      }
      final u4 = m.group(2);
      if (u4 != null) {
        return String.fromCharCode(int.parse(u4, radix: 16));
      }
      final u8 = m.group(3);
      if (u8 != null) {
        return String.fromCharCode(int.parse(u8, radix: 16));
      }
      return m.group(0)!;
    },
  );

  static ({bool isArrayTable, String tableName})? _parseHeaderLine(
    String trimmedLeft,
  ) {
    final isArray = trimmedLeft.startsWith('[[');
    final openLen = isArray ? 2 : 1;
    var inDouble = false;
    var inSingle = false;
    var escaped = false;

    for (var i = openLen; i < trimmedLeft.length; i++) {
      final ch = trimmedLeft[i];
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
          if (i + 1 >= trimmedLeft.length || trimmedLeft[i + 1] != ']') {
            return null;
          }
        } else if (i + 1 < trimmedLeft.length && trimmedLeft[i + 1] == ']') {
          return null;
        }
        final tail = trimmedLeft.substring(i + openLen);
        if (!RegExp(r'^[ \t]*(?:#.*)?$').hasMatch(tail)) return null;
        final tableName = trimmedLeft.substring(openLen, i).trim();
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
      return unescapeTomlString(trimmed.substring(1, trimmed.length - 1));
    }
    if (trimmed.length >= 2 &&
        trimmed.startsWith("'") &&
        trimmed.endsWith("'")) {
      return trimmed.substring(1, trimmed.length - 1);
    }
    return trimmed;
  }

  static ({String serverId, List<String> suffixSegments})?
  _parseMcpServersTable(String tableName) {
    final parts = _splitTomlTablePath(tableName);
    if (parts == null || parts.length < 2) return null;
    for (final part in parts) {
      if (part.trim().isEmpty) return null;
    }
    if (_parseTomlKeyToken(parts[0]).toLowerCase() != 'mcp_servers') {
      return null;
    }
    final serverId = _parseTomlKeyToken(parts[1]);
    if (serverId.isEmpty) return null;
    final suffixSegments = [
      for (final part in parts.sublist(2)) _parseTomlKeyToken(part),
    ];
    return (serverId: serverId, suffixSegments: suffixSegments);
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

  static bool _isEnvSuffix(List<String> suffixSegments) =>
      suffixSegments.isNotEmpty && suffixSegments.first == 'env';

  static String _rewriteNestedHeader(
    String chunk,
    String canonicalId,
    List<String> suffixSegments,
  ) {
    final newline = chunk.indexOf('\n');
    final formattedId = formatTomlKey(canonicalId);
    final formattedSuffix = suffixSegments.map(formatTomlKey).join('.');
    final header = '[mcp_servers.$formattedId.$formattedSuffix]';
    if (newline < 0) return '$header\n';
    final hasCr = newline > 0 && chunk[newline - 1] == '\r';
    return '$header${hasCr ? '\r' : ''}${chunk.substring(newline)}';
  }

  static String _collapseBlankLines(String source) =>
      source.replaceAll(RegExp(r'\n{3,}'), '\n\n');
}

class _TomlBodyParser {
  _TomlBodyParser(this.src);

  static const Object unparsedValue = Object();
  static final RegExp _bareKeyReg = RegExp(r'[A-Za-z0-9_-]+');

  final String src;
  int _pos = 0;

  bool get isAtEnd => _pos >= src.length;

  void skipTrivia() {
    while (_pos < src.length) {
      final ch = src[_pos];
      if (ch == ' ' || ch == '\t' || ch == '\r' || ch == '\n') {
        _pos++;
        continue;
      }
      if (ch == '#') {
        while (_pos < src.length && src[_pos] != '\n') {
          _pos++;
        }
        continue;
      }
      break;
    }
  }

  void skipHorizontalWs() {
    while (_pos < src.length && (src[_pos] == ' ' || src[_pos] == '\t')) {
      _pos++;
    }
  }

  void skipToNextLine() {
    var inDouble = false;
    var inSingle = false;
    var escaped = false;
    while (_pos < src.length) {
      final ch = src[_pos];
      _pos++;
      if (ch == '\n' && !inDouble && !inSingle) {
        return;
      }
      if (inDouble) {
        if (escaped) {
          escaped = false;
        } else if (ch == r'\') {
          escaped = true;
        } else if (ch == '"') {
          inDouble = false;
        }
      } else if (inSingle) {
        if (ch == "'") inSingle = false;
      } else if (ch == '"') {
        inDouble = true;
      } else if (ch == "'") {
        inSingle = true;
      }
    }
  }

  bool consumeChar(String expected) {
    if (_pos < src.length && src[_pos] == expected) {
      _pos++;
      return true;
    }
    return false;
  }

  List<String>? readKeyPath() {
    final segments = <String>[];
    while (true) {
      skipHorizontalWs();
      final seg = _readKeySegment();
      if (seg == null) return null;
      segments.add(seg);
      skipHorizontalWs();
      if (_pos < src.length && src[_pos] == '.') {
        _pos++;
        continue;
      }
      break;
    }
    return segments;
  }

  String? _readKeySegment() {
    if (_pos >= src.length) return null;
    if (src[_pos] == '"') return _readBasicString();
    if (src[_pos] == "'") return _readLiteralString();
    final match = _bareKeyReg.matchAsPrefix(src, _pos);
    if (match == null) return null;
    _pos = match.end;
    return match.group(0)!;
  }

  Object? readValue() {
    if (_pos >= src.length) return unparsedValue;
    if (src.startsWith('"""', _pos)) return _readMultilineBasicString();
    if (src.startsWith("'''", _pos)) return _readMultilineLiteralString();
    final ch = src[_pos];
    if (ch == '"') return _readBasicString();
    if (ch == "'") return _readLiteralString();
    if (ch == '[') return _readStringArray();
    if (ch == '{') return _readInlineTable();
    if (src.startsWith('true', _pos) && _isTokenBoundary(_pos + 4)) {
      _pos += 4;
      return true;
    }
    if (src.startsWith('false', _pos) && _isTokenBoundary(_pos + 5)) {
      _pos += 5;
      return false;
    }
    return unparsedValue;
  }

  bool _isTokenBoundary(int index) {
    if (index >= src.length) return true;
    final ch = src[index];
    return ch == ' ' ||
        ch == '\t' ||
        ch == '\r' ||
        ch == '\n' ||
        ch == '#' ||
        ch == ',' ||
        ch == ']' ||
        ch == '}';
  }

  String? _readBasicString() {
    if (_pos >= src.length || src[_pos] != '"') return null;
    final raw = StringBuffer();
    var escaped = false;
    for (var i = _pos + 1; i < src.length; i++) {
      final ch = src[i];
      if (escaped) {
        raw.write(ch);
        escaped = false;
        continue;
      }
      if (ch == r'\') {
        raw.write(ch);
        escaped = true;
        continue;
      }
      if (ch == '\n' || ch == '\r') {
        _pos = i;
        return null;
      }
      if (ch == '"') {
        _pos = i + 1;
        return CodexMcpTomlRewriter.unescapeTomlString(raw.toString());
      }
      raw.write(ch);
    }
    _pos = src.length;
    return null;
  }

  String? _readLiteralString() {
    if (_pos >= src.length || src[_pos] != "'") return null;
    var i = _pos + 1;
    while (i < src.length) {
      final ch = src[i];
      if (ch == '\n' || ch == '\r') {
        _pos = i;
        return null;
      }
      if (ch == "'") {
        final value = src.substring(_pos + 1, i);
        _pos = i + 1;
        return value;
      }
      i++;
    }
    _pos = src.length;
    return null;
  }

  String? _readMultilineBasicString() {
    if (!src.startsWith('"""', _pos)) return null;
    var i = _pos + 3;
    if (i < src.length && src[i] == '\r') i++;
    if (i < src.length && src[i] == '\n') i++;
    final raw = StringBuffer();
    while (i < src.length) {
      if (src.startsWith('"""', i)) {
        var end = i + 3;
        var extra = 0;
        while (end < src.length && src[end] == '"' && extra < 2) {
          raw.write('"');
          end++;
          extra++;
        }
        _pos = end;
        return CodexMcpTomlRewriter.unescapeTomlString(raw.toString());
      }
      final ch = src[i];
      if (ch == r'\' && i + 1 < src.length) {
        final next = src[i + 1];
        if (next == ' ' || next == '\t' || next == '\r' || next == '\n') {
          var j = i + 1;
          var sawNewline = false;
          while (j < src.length &&
              (src[j] == ' ' ||
                  src[j] == '\t' ||
                  src[j] == '\r' ||
                  src[j] == '\n')) {
            if (src[j] == '\n') sawNewline = true;
            j++;
          }
          if (sawNewline) {
            i = j;
            continue;
          }
        }
        raw.write(ch);
        raw.write(next);
        i += 2;
        continue;
      }
      raw.write(ch);
      i++;
    }
    _pos = src.length;
    return null;
  }

  String? _readMultilineLiteralString() {
    if (!src.startsWith("'''", _pos)) return null;
    var i = _pos + 3;
    if (i < src.length && src[i] == '\r') i++;
    if (i < src.length && src[i] == '\n') i++;
    final start = i;
    while (i < src.length) {
      if (src.startsWith("'''", i)) {
        var end = i + 3;
        var extra = 0;
        while (end < src.length && src[end] == "'" && extra < 2) {
          end++;
          extra++;
        }
        _pos = end;
        return src.substring(start, i + extra);
      }
      i++;
    }
    _pos = src.length;
    return null;
  }

  List<String>? _readStringArray() {
    if (_pos >= src.length || src[_pos] != '[') return null;
    _pos++; // '['
    final items = <String>[];
    while (_pos < src.length) {
      skipTrivia();
      if (_pos >= src.length) return null;
      if (src[_pos] == ']') {
        _pos++;
        return items;
      }
      final item = readValue();
      if (item is String) {
        items.add(item);
      } else if (item == unparsedValue) {
        // Skip unrecognized element token without losing array sync.
        while (_pos < src.length &&
            src[_pos] != ',' &&
            src[_pos] != ']' &&
            src[_pos] != '\n') {
          _pos++;
        }
      }
      skipTrivia();
      if (_pos < src.length && src[_pos] == ',') {
        _pos++;
      } else if (_pos < src.length && src[_pos] != ']') {
        // Recover cleanly if malformed separator appears inside array.
        while (_pos < src.length &&
            src[_pos] != ',' &&
            src[_pos] != ']' &&
            src[_pos] != '\n') {
          _pos++;
        }
        if (_pos < src.length && src[_pos] == ',') _pos++;
      }
    }
    return null;
  }

  Map<String, String>? _readInlineTable() {
    if (_pos >= src.length || src[_pos] != '{') return null;
    _pos++; // '{'
    final result = <String, String>{};
    while (_pos < src.length) {
      skipHorizontalWs();
      if (_pos >= src.length) return null;
      if (src[_pos] == '}') {
        _pos++;
        return result;
      }
      final keyPath = readKeyPath();
      if (keyPath == null || keyPath.isEmpty) {
        _skipToInlineTableClose();
        return result;
      }
      skipHorizontalWs();
      if (!consumeChar('=')) {
        _skipToInlineTableClose();
        return result;
      }
      skipHorizontalWs();
      final val = readValue();
      if (val is String && keyPath.length == 1) {
        result[keyPath.first] = val;
      } else if (val == unparsedValue) {
        while (_pos < src.length &&
            src[_pos] != ',' &&
            src[_pos] != '}') {
          _pos++;
        }
      }
      skipHorizontalWs();
      if (_pos < src.length && src[_pos] == ',') {
        _pos++;
      } else if (_pos < src.length && src[_pos] == '}') {
        _pos++;
        return result;
      } else {
        _skipToInlineTableClose();
        return result;
      }
    }
    return null;
  }

  void _skipToInlineTableClose() {
    var inDouble = false;
    var inSingle = false;
    var escaped = false;
    while (_pos < src.length) {
      final ch = src[_pos];
      _pos++;
      if (inDouble) {
        if (escaped) {
          escaped = false;
        } else if (ch == r'\') {
          escaped = true;
        } else if (ch == '"') {
          inDouble = false;
        }
      } else if (inSingle) {
        if (ch == "'") inSingle = false;
      } else if (ch == '"') {
        inDouble = true;
      } else if (ch == "'") {
        inSingle = true;
      } else if (ch == '}') {
        return;
      }
    }
  }
}

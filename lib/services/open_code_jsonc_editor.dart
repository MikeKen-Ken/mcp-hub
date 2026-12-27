import 'dart:convert';

import '../models/mcp_server_entry.dart';
import 'mcp_client_config.dart';

/// In-place JSONC editor for OpenCode `opencode.jsonc` / `opencode.json`.
///
/// Patches `mcp.servers` (and migrates/removes legacy flat `mcp.<id>` entries)
/// while preserving top-level, sibling, and inline comments and formatting
/// outside the edited server entries.
abstract final class OpenCodeJsoncEditor {
  static String upsert(
    String? existing, {
    required List<McpServerEntry> servers,
    Set<String> managedIds = const {},
    Set<String> removeIds = const {},
    Map<String, String> environment = const {},
    Map<String, Map<String, String>> extraHeadersByServerId = const {},
  }) {
    final targetLowers = {...managedIds, ...removeIds}
        .map((e) => e.toLowerCase())
        .toSet();
    final desiredEntries = <String, Map<String, dynamic>>{
      for (final server in servers)
        server.id: McpClientConfig.buildOpenCodeServerEntry(
          server,
          environment: environment,
          extraHeaders: extraHeadersByServerId[server.id] ?? const {},
        ),
    };

    if (existing == null || existing.trim().isEmpty) {
      return const JsonEncoder.withIndent('  ').convert({
        'mcp': {'servers': desiredEntries},
      });
    }

    final decoded = McpClientConfig.decodeJsonc(existing);
    if (decoded is! Map<String, dynamic>) {
      throw const FormatException('OpenCode opencode.json 根节点必须是对象');
    }

    final rootObj = _JsoncParser(existing).parseRootObject();
    final eol = existing.contains('\r\n') ? '\r\n' : '\n';
    final edits = <_TextEdit>[];

    final mcpEntry = _findEntry(rootObj, 'mcp');
    if (mcpEntry == null) {
      final mcpValue = <String, dynamic>{'servers': desiredEntries};
      _planObjectEdits(
        source: existing,
        obj: rootObj,
        eol: eol,
        deleteIndices: const {},
        replaceValues: const {},
        appendEntries: [MapEntry('mcp', mcpValue)],
        edits: edits,
      );
      return _applyEdits(existing, edits);
    }

    final mcpObj = mcpEntry.childObject;
    if (mcpObj == null) {
      final mcpValue = <String, dynamic>{'servers': desiredEntries};
      edits.add(
        _TextEdit(
          mcpEntry.valueStart,
          mcpEntry.valueEnd,
          _formatIndentedJson(mcpValue, mcpEntry.indent, eol),
        ),
      );
      return _applyEdits(existing, edits);
    }

    final decodedMcp = decoded['mcp'];
    final mcpDecodedMap = decodedMcp is Map
        ? decodedMcp.map((k, v) => MapEntry(k.toString(), v))
        : const <String, dynamic>{};

    final legacyDeletes = <int>{};
    final legacyMigrated = <String, Map<String, dynamic>>{};
    final serversEntry = _findEntry(mcpObj, 'servers');
    final existingServerLowers = <String>{
      if (serversEntry?.childObject != null)
        for (final e in serversEntry!.childObject!.entries)
          e.key.toLowerCase(),
    };

    for (var i = 0; i < mcpObj.entries.length; i++) {
      final entry = mcpObj.entries[i];
      if (entry.key == 'servers' || entry.key == 'timeout') continue;
      final rawVal = mcpDecodedMap[entry.key];
      if (!McpClientConfig.isOpenCodeServerEntry(rawVal)) continue;

      legacyDeletes.add(i);
      final lower = entry.key.toLowerCase();
      if (targetLowers.contains(lower)) continue;
      if (!existingServerLowers.add(lower)) continue;
      final normalized = Map<String, dynamic>.from(
        (rawVal as Map).map((k, v) => MapEntry(k.toString(), v)),
      );
      final legacyEnabled = normalized.remove('enabled');
      if (legacyEnabled == false && !normalized.containsKey('disabled')) {
        normalized['disabled'] = true;
      }
      legacyMigrated[entry.key] = normalized;
    }

    if (serversEntry == null) {
      final combined = <String, dynamic>{
        ...legacyMigrated,
        ...desiredEntries,
      };
      _planObjectEdits(
        source: existing,
        obj: mcpObj,
        eol: eol,
        deleteIndices: legacyDeletes,
        replaceValues: const {},
        appendEntries: [MapEntry('servers', combined)],
        edits: edits,
      );
      return _applyEdits(existing, edits);
    }

    final serversObj = serversEntry.childObject;
    if (serversObj == null) {
      final combined = <String, dynamic>{
        ...legacyMigrated,
        ...desiredEntries,
      };
      _planObjectEdits(
        source: existing,
        obj: mcpObj,
        eol: eol,
        deleteIndices: legacyDeletes,
        replaceValues: {'servers': combined},
        appendEntries: const [],
        edits: edits,
      );
      return _applyEdits(existing, edits);
    }

    // Legacy flat keys in mcpObj live strictly outside serversObj's interior.
    if (legacyDeletes.isNotEmpty) {
      _planObjectEdits(
        source: existing,
        obj: mcpObj,
        eol: eol,
        deleteIndices: legacyDeletes,
        replaceValues: const {},
        appendEntries: const [],
        edits: edits,
      );
    }

    final serverDeletes = <int>{};
    final serverReplacements = <String, Object?>{};
    final handledIds = <String>{};

    for (var i = 0; i < serversObj.entries.length; i++) {
      final entry = serversObj.entries[i];
      final lower = entry.key.toLowerCase();
      if (!targetLowers.contains(lower)) continue;
      if (desiredEntries.containsKey(entry.key)) {
        serverReplacements[entry.key] = desiredEntries[entry.key];
        handledIds.add(entry.key);
      } else {
        serverDeletes.add(i);
      }
    }

    final serverAppends = <MapEntry<String, Object?>>[
      for (final entry in legacyMigrated.entries)
        if (!desiredEntries.keys.any(
          (k) => k.toLowerCase() == entry.key.toLowerCase(),
        ))
          MapEntry(entry.key, entry.value),
      for (final server in servers)
        if (!handledIds.contains(server.id))
          MapEntry(server.id, desiredEntries[server.id]),
    ];

    _planObjectEdits(
      source: existing,
      obj: serversObj,
      eol: eol,
      deleteIndices: serverDeletes,
      replaceValues: serverReplacements,
      appendEntries: serverAppends,
      edits: edits,
    );

    return _applyEdits(existing, edits);
  }

  static _JsoncEntry? _findEntry(_JsoncObject obj, String key) {
    for (final entry in obj.entries) {
      if (entry.key == key) return entry;
    }
    return null;
  }

  static void _planObjectEdits({
    required String source,
    required _JsoncObject obj,
    required String eol,
    required Set<int> deleteIndices,
    required Map<String, Object?> replaceValues,
    required List<MapEntry<String, Object?>> appendEntries,
    required List<_TextEdit> edits,
  }) {
    final kept = <int>[
      for (var i = 0; i < obj.entries.length; i++)
        if (!deleteIndices.contains(i)) i,
    ];
    final hadTrailingComma =
        obj.entries.isNotEmpty && obj.entries.last.commaIndex != null;

    for (var i = 0; i < obj.entries.length; i++) {
      final entry = obj.entries[i];
      if (deleteIndices.contains(i)) {
        final delEndRaw = entry.commaIndex != null
            ? entry.commaIndex! + 1
            : entry.valueEnd;
        final lineStart = _lineStart(source, entry.keyStart);
        final onlyWsBefore = _isHorizontalWs(
          source,
          lineStart,
          entry.keyStart,
        );
        final delStart = onlyWsBefore ? lineStart : entry.keyStart;
        var delEnd = delEndRaw;
        if (onlyWsBefore) {
          final afterEnd = _consumeWsAndSingleNewline(source, delEndRaw);
          if (afterEnd != null) {
            delEnd = afterEnd;
          }
        }
        edits.add(_TextEdit(delStart, delEnd, ''));
        continue;
      }

      final isLastKept = kept.isNotEmpty && i == kept.last;
      final hasReplace = replaceValues.containsKey(entry.key);
      final needsCommaAfterLast = isLastKept &&
          appendEntries.isNotEmpty &&
          entry.commaIndex == null;
      final dropTrailingComma = isLastKept &&
          appendEntries.isEmpty &&
          entry.commaIndex != null &&
          !hadTrailingComma;

      if (hasReplace && needsCommaAfterLast) {
        final formatted = _formatIndentedJson(
          replaceValues[entry.key],
          entry.indent,
          eol,
        );
        edits.add(_TextEdit(entry.valueStart, entry.valueEnd, '$formatted,'));
      } else {
        if (hasReplace) {
          final formatted = _formatIndentedJson(
            replaceValues[entry.key],
            entry.indent,
            eol,
          );
          edits.add(_TextEdit(entry.valueStart, entry.valueEnd, formatted));
        }
        if (needsCommaAfterLast) {
          edits.add(_TextEdit(entry.valueEnd, entry.valueEnd, ','));
        }
      }

      if (dropTrailingComma) {
        edits.add(_TextEdit(entry.commaIndex!, entry.commaIndex! + 1, ''));
      }
    }

    if (appendEntries.isNotEmpty) {
      final entryIndent = _resolveEntryIndent(source, obj);
      final closeIndent = _leadingHorizontalWs(source, obj.closeBrace);
      final formattedLines = <String>[];
      for (var idx = 0; idx < appendEntries.length; idx++) {
        final item = appendEntries[idx];
        final isLast = idx == appendEntries.length - 1;
        final suffix = (!isLast || hadTrailingComma) ? ',' : '';
        final keyJson = jsonEncode(item.key);
        final valJson = _formatIndentedJson(item.value, entryIndent, eol);
        formattedLines.add('$entryIndent$keyJson: $valJson$suffix');
      }
      final block = formattedLines.join(eol);

      final interior = source.substring(obj.openBrace + 1, obj.closeBrace);
      final singleLineEmpty = obj.entries.isEmpty && interior.trim().isEmpty && !interior.contains('\n');
      if (singleLineEmpty) {
        edits.add(
          _TextEdit(
            obj.openBrace + 1,
            obj.closeBrace,
            '$eol$block$eol$closeIndent',
          ),
        );
      } else {
        final closeLineStart = _lineStart(source, obj.closeBrace);
        final onlyWsBeforeClose = _isHorizontalWs(
          source,
          closeLineStart,
          obj.closeBrace,
        );
        if (onlyWsBeforeClose && closeLineStart > obj.openBrace) {
          edits.add(_TextEdit(closeLineStart, closeLineStart, '$block$eol'));
        } else {
          edits.add(
            _TextEdit(
              obj.closeBrace,
              obj.closeBrace,
              '$eol$block$eol$closeIndent',
            ),
          );
        }
      }
    }
  }

  static String _applyEdits(String source, List<_TextEdit> edits) {
    if (edits.isEmpty) return source;
    final sorted = List<_TextEdit>.from(edits)
      ..sort((a, b) {
        final byStart = b.start.compareTo(a.start);
        if (byStart != 0) return byStart;
        return b.end.compareTo(a.end);
      });
    var result = source;
    for (final edit in sorted) {
      result = result.replaceRange(edit.start, edit.end, edit.replacement);
    }
    return result;
  }

  static String _formatIndentedJson(
    Object? value,
    String baseIndent,
    String eol,
  ) {
    final encoded = const JsonEncoder.withIndent('  ').convert(value);
    final lines = encoded.split('\n');
    if (lines.length == 1) return lines.first;
    final buf = StringBuffer(lines.first);
    for (var i = 1; i < lines.length; i++) {
      buf.write(eol);
      buf.write(baseIndent);
      buf.write(lines[i]);
    }
    return buf.toString();
  }

  static String _resolveEntryIndent(String source, _JsoncObject obj) {
    if (obj.entries.isNotEmpty) {
      return obj.entries.first.indent;
    }
    return '${_leadingHorizontalWs(source, obj.openBrace)}  ';
  }

  static int _lineStart(String source, int index) {
    var pos = index;
    while (pos > 0 && source[pos - 1] != '\n') {
      pos--;
    }
    return pos;
  }

  static String _leadingHorizontalWs(String source, int index) {
    final start = _lineStart(source, index);
    var end = start;
    while (end < index && (source[end] == ' ' || source[end] == '\t')) {
      end++;
    }
    return source.substring(start, end);
  }

  static bool _isHorizontalWs(String source, int start, int end) {
    for (var i = start; i < end; i++) {
      final ch = source[i];
      if (ch != ' ' && ch != '\t') return false;
    }
    return true;
  }

  static int? _consumeWsAndSingleNewline(String source, int start) {
    var pos = start;
    while (pos < source.length && (source[pos] == ' ' || source[pos] == '\t')) {
      pos++;
    }
    if (pos < source.length && source[pos] == '\r') {
      pos++;
      if (pos < source.length && source[pos] == '\n') {
        return pos + 1;
      }
      return pos;
    }
    if (pos < source.length && source[pos] == '\n') {
      return pos + 1;
    }
    return null;
  }
}

class _TextEdit {
  const _TextEdit(this.start, this.end, this.replacement);

  final int start;
  final int end;
  final String replacement;
}

class _JsoncObject {
  const _JsoncObject({
    required this.openBrace,
    required this.closeBrace,
    required this.entries,
  });

  final int openBrace;
  final int closeBrace;
  final List<_JsoncEntry> entries;
}

class _JsoncEntry {
  const _JsoncEntry({
    required this.key,
    required this.keyStart,
    required this.colonIndex,
    required this.valueStart,
    required this.valueEnd,
    required this.commaIndex,
    required this.indent,
    this.childObject,
  });

  final String key;
  final int keyStart;
  final int colonIndex;
  final int valueStart;
  final int valueEnd;
  final int? commaIndex;
  final String indent;
  final _JsoncObject? childObject;
}

class _JsoncParser {
  _JsoncParser(this.src);

  final String src;
  int _pos = 0;

  _JsoncObject parseRootObject() {
    _skipTrivia();
    if (_pos >= src.length || src[_pos] != '{') {
      throw const FormatException('OpenCode opencode.json 根节点必须是对象');
    }
    return _parseObject();
  }

  _JsoncObject _parseObject() {
    final openBrace = _pos;
    _pos++; // '{'
    final entries = <_JsoncEntry>[];
    while (true) {
      _skipTrivia();
      if (_pos >= src.length) {
        throw const FormatException('Unterminated JSONC object');
      }
      if (src[_pos] == '}') {
        final closeBrace = _pos;
        _pos++;
        return _JsoncObject(
          openBrace: openBrace,
          closeBrace: closeBrace,
          entries: entries,
        );
      }
      if (src[_pos] != '"') {
        throw FormatException('Expected object key at $_pos');
      }
      final keyStart = _pos;
      _skipString();
      final keyEnd = _pos;
      final key = jsonDecode(src.substring(keyStart, keyEnd)) as String;
      final indent = OpenCodeJsoncEditor._leadingHorizontalWs(src, keyStart);

      _skipTrivia();
      if (_pos >= src.length || src[_pos] != ':') {
        throw FormatException('Expected ":" after key at $_pos');
      }
      final colonIndex = _pos;
      _pos++;

      _skipTrivia();
      final valueStart = _pos;
      _JsoncObject? childObj;
      if (_pos < src.length && src[_pos] == '{') {
        childObj = _parseObject();
      } else {
        _skipValue();
      }
      final valueEnd = _pos;

      _skipTrivia();
      int? commaIndex;
      if (_pos < src.length && src[_pos] == ',') {
        commaIndex = _pos;
        _pos++;
      }
      entries.add(
        _JsoncEntry(
          key: key,
          keyStart: keyStart,
          colonIndex: colonIndex,
          valueStart: valueStart,
          valueEnd: valueEnd,
          commaIndex: commaIndex,
          indent: indent,
          childObject: childObj,
        ),
      );
      if (commaIndex == null) {
        _skipTrivia();
        if (_pos >= src.length || src[_pos] != '}') {
          throw FormatException('Expected "}" or "," at $_pos');
        }
        final closeBrace = _pos;
        _pos++;
        return _JsoncObject(
          openBrace: openBrace,
          closeBrace: closeBrace,
          entries: entries,
        );
      }
    }
  }

  void _skipValue() {
    if (_pos >= src.length) {
      throw const FormatException('Unexpected EOF in JSONC value');
    }
    switch (src[_pos]) {
      case '{':
        _parseObject();
      case '[':
        _skipArray();
      case '"':
        _skipString();
      default:
        while (_pos < src.length) {
          final ch = src[_pos];
          if (ch == ',' ||
              ch == '}' ||
              ch == ']' ||
              ch == ' ' ||
              ch == '\t' ||
              ch == '\r' ||
              ch == '\n' ||
              ch == '/') {
            break;
          }
          _pos++;
        }
    }
  }

  void _skipArray() {
    _pos++; // '['
    while (true) {
      _skipTrivia();
      if (_pos >= src.length) {
        throw const FormatException('Unterminated JSONC array');
      }
      if (src[_pos] == ']') {
        _pos++;
        return;
      }
      _skipValue();
      _skipTrivia();
      if (_pos < src.length && src[_pos] == ',') {
        _pos++;
      }
    }
  }

  void _skipString() {
    _pos++; // opening '"'
    var escaped = false;
    while (_pos < src.length) {
      final ch = src[_pos];
      _pos++;
      if (escaped) {
        escaped = false;
      } else if (ch == r'\') {
        escaped = true;
      } else if (ch == '"') {
        return;
      }
    }
    throw const FormatException('Unterminated JSONC string');
  }

  void _skipTrivia() {
    while (_pos < src.length) {
      final ch = src[_pos];
      if (ch == ' ' || ch == '\t' || ch == '\r' || ch == '\n') {
        _pos++;
        continue;
      }
      if (ch == '/' && _pos + 1 < src.length) {
        final next = src[_pos + 1];
        if (next == '/') {
          _pos += 2;
          while (_pos < src.length && src[_pos] != '\n') {
            _pos++;
          }
          continue;
        }
        if (next == '*') {
          _pos += 2;
          while (_pos + 1 < src.length &&
              !(src[_pos] == '*' && src[_pos + 1] == '/')) {
            _pos++;
          }
          if (_pos + 1 >= src.length) {
            throw const FormatException('Unterminated block comment');
          }
          _pos += 2;
          continue;
        }
      }
      break;
    }
  }
}

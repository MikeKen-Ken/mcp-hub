import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show visibleForTesting;

enum DiffLineKind { context, added, removed }

class DiffLine {
  const DiffLine({
    required this.kind,
    required this.text,
    this.oldLineNumber,
    this.newLineNumber,
  });

  final DiffLineKind kind;
  final String text;
  final int? oldLineNumber;
  final int? newLineNumber;
}

class DiffHunk {
  const DiffHunk({
    required this.oldStart,
    required this.oldCount,
    required this.newStart,
    required this.newCount,
    required this.lines,
  });

  final int oldStart;
  final int oldCount;
  final int newStart;
  final int newCount;
  final List<DiffLine> lines;

  String get header => '@@ -$oldStart,$oldCount +$newStart,$newCount @@';
}

class SplitDiffRow {
  const SplitDiffRow({this.left, this.right});

  final DiffLine? left;
  final DiffLine? right;
}

class TextDiffResult {
  const TextDiffResult({
    required this.allLines,
    required this.hunks,
    required this.addedLines,
    required this.removedLines,
    this.truncated = false,
    this.onlyLineEndingChanged = false,
    this.onlyTrailingNewlineChanged = false,
  });

  final List<DiffLine> allLines;
  final List<DiffHunk> hunks;
  final int addedLines;
  final int removedLines;
  final bool truncated;
  final bool onlyLineEndingChanged;
  final bool onlyTrailingNewlineChanged;

  bool get hasChanges => addedLines > 0 || removedLines > 0;
}

/// Pure Dart line-level Myers diff engine with context-hunk collapsing and
/// safety bounds for large files.
abstract final class LineDiffEngine {
  static TextDiffResult diff(
    String oldText,
    String newText, {
    int contextLines = 3,
    int maxLines = 8000,
    int maxEditDistance = 2000,
  }) {
    final normalizedOld = _normalizeLineEndings(oldText);
    final normalizedNew = _normalizeLineEndings(newText);
    final onlyLineEndingChanged =
        oldText != newText && normalizedOld == normalizedNew;

    final oldLines = _splitLines(normalizedOld);
    final newLines = _splitLines(normalizedNew);

    if (onlyLineEndingChanged) {
      final contextOnly = [
        for (var i = 0; i < newLines.length; i++)
          DiffLine(
            kind: DiffLineKind.context,
            text: newLines[i],
            oldLineNumber: i + 1,
            newLineNumber: i + 1,
          ),
      ];
      return TextDiffResult(
        allLines: contextOnly,
        hunks: const [],
        addedLines: 0,
        removedLines: 0,
        onlyLineEndingChanged: true,
      );
    }

    if (normalizedOld != normalizedNew &&
        _listsEqual(oldLines, newLines)) {
      final contextOnly = [
        for (var i = 0; i < newLines.length; i++)
          DiffLine(
            kind: DiffLineKind.context,
            text: newLines[i],
            oldLineNumber: i + 1,
            newLineNumber: i + 1,
          ),
      ];
      return TextDiffResult(
        allLines: contextOnly,
        hunks: const [],
        addedLines: 0,
        removedLines: 0,
        onlyTrailingNewlineChanged: true,
      );
    }

    var prefix = 0;
    final minLen = math.min(oldLines.length, newLines.length);
    while (prefix < minLen && oldLines[prefix] == newLines[prefix]) {
      prefix++;
    }

    var suffix = 0;
    while (suffix < minLen - prefix &&
        oldLines[oldLines.length - 1 - suffix] ==
            newLines[newLines.length - 1 - suffix]) {
      suffix++;
    }

    final oldMiddle = oldLines.sublist(prefix, oldLines.length - suffix);
    final newMiddle = newLines.sublist(prefix, newLines.length - suffix);

    List<_DiffOp> middleOps;
    var truncated = false;

    if (oldLines.length > maxLines || newLines.length > maxLines) {
      truncated = true;
      middleOps = _fallbackReplaceOps(oldMiddle, newMiddle);
    } else if (oldMiddle.isEmpty && newMiddle.isEmpty) {
      middleOps = const [];
    } else if (oldMiddle.isEmpty) {
      middleOps = [
        for (final line in newMiddle) _DiffOp(DiffLineKind.added, line),
      ];
    } else if (newMiddle.isEmpty) {
      middleOps = [
        for (final line in oldMiddle) _DiffOp(DiffLineKind.removed, line),
      ];
    } else {
      final myers = _myersDiff(
        oldMiddle,
        newMiddle,
        maxEditDistance: maxEditDistance,
      );
      if (myers == null) {
        truncated = true;
        middleOps = _fallbackReplaceOps(oldMiddle, newMiddle);
      } else {
        middleOps = myers;
      }
    }

    final allLines = <DiffLine>[];
    var oldNo = 1;
    var newNo = 1;

    for (var i = 0; i < prefix; i++) {
      allLines.add(
        DiffLine(
          kind: DiffLineKind.context,
          text: oldLines[i],
          oldLineNumber: oldNo++,
          newLineNumber: newNo++,
        ),
      );
    }

    var addedCount = 0;
    var removedCount = 0;
    for (final op in middleOps) {
      switch (op.kind) {
        case DiffLineKind.context:
          allLines.add(
            DiffLine(
              kind: DiffLineKind.context,
              text: op.text,
              oldLineNumber: oldNo++,
              newLineNumber: newNo++,
            ),
          );
        case DiffLineKind.removed:
          removedCount++;
          allLines.add(
            DiffLine(
              kind: DiffLineKind.removed,
              text: op.text,
              oldLineNumber: oldNo++,
            ),
          );
        case DiffLineKind.added:
          addedCount++;
          allLines.add(
            DiffLine(
              kind: DiffLineKind.added,
              text: op.text,
              newLineNumber: newNo++,
            ),
          );
      }
    }

    for (var i = oldLines.length - suffix; i < oldLines.length; i++) {
      allLines.add(
        DiffLine(
          kind: DiffLineKind.context,
          text: oldLines[i],
          oldLineNumber: oldNo++,
          newLineNumber: newNo++,
        ),
      );
    }

    final hunks = _buildHunks(allLines, contextLines: contextLines);
    return TextDiffResult(
      allLines: allLines,
      hunks: hunks,
      addedLines: addedCount,
      removedLines: removedCount,
      truncated: truncated,
    );
  }

  static List<SplitDiffRow> buildSplitRows(List<DiffLine> lines) {
    final rows = <SplitDiffRow>[];
    var i = 0;
    while (i < lines.length) {
      final line = lines[i];
      if (line.kind == DiffLineKind.context) {
        rows.add(SplitDiffRow(left: line, right: line));
        i++;
        continue;
      }

      final removed = <DiffLine>[];
      final added = <DiffLine>[];
      while (i < lines.length && lines[i].kind != DiffLineKind.context) {
        if (lines[i].kind == DiffLineKind.removed) {
          removed.add(lines[i]);
        } else {
          added.add(lines[i]);
        }
        i++;
      }

      final maxRun = math.max(removed.length, added.length);
      for (var k = 0; k < maxRun; k++) {
        rows.add(
          SplitDiffRow(
            left: k < removed.length ? removed[k] : null,
            right: k < added.length ? added[k] : null,
          ),
        );
      }
    }
    return rows;
  }

  static String toUnifiedPatch({
    required String displayPath,
    required TextDiffResult result,
  }) {
    final normalized = displayPath.replaceAll('\\', '/');
    final buf = StringBuffer()
      ..writeln('--- a/$normalized')
      ..writeln('+++ b/$normalized');
    if (result.onlyLineEndingChanged) {
      buf.writeln('# Line endings changed (CRLF <-> LF)');
      return buf.toString();
    }
    if (result.onlyTrailingNewlineChanged) {
      buf.writeln('# Trailing newline changed');
      return buf.toString();
    }
    for (final hunk in result.hunks) {
      buf.writeln(hunk.header);
      for (final line in hunk.lines) {
        final prefix = switch (line.kind) {
          DiffLineKind.context => ' ',
          DiffLineKind.added => '+',
          DiffLineKind.removed => '-',
        };
        buf.writeln('$prefix${line.text}');
      }
    }
    return buf.toString();
  }

  static bool _listsEqual(List<String> a, List<String> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  static String _normalizeLineEndings(String text) {
    return text.replaceAll('\r\n', '\n').replaceAll('\r', '\n');
  }

  static List<String> _splitLines(String text) {
    if (text.isEmpty) return const [];
    final lines = text.split('\n');
    if (lines.isNotEmpty && lines.last.isEmpty) {
      lines.removeLast();
    }
    return lines;
  }

  static List<_DiffOp> _fallbackReplaceOps(
    List<String> oldMiddle,
    List<String> newMiddle,
  ) {
    return [
      for (final line in oldMiddle) _DiffOp(DiffLineKind.removed, line),
      for (final line in newMiddle) _DiffOp(DiffLineKind.added, line),
    ];
  }

  @visibleForTesting
  static int measureMyersTraceIntsForTest(
    List<String> a,
    List<String> b, {
    int maxEditDistance = 2000,
  }) {
    var total = 0;
    _myersDiff(
      a,
      b,
      maxEditDistance: maxEditDistance,
      onTraceRowLength: (len) => total += len,
    );
    return total;
  }

  static List<_DiffOp>? _myersDiff(
    List<String> a,
    List<String> b, {
    required int maxEditDistance,
    void Function(int length)? onTraceRowLength,
  }) {
    final n = a.length;
    final m = b.length;
    final maxD = math.min(n + m, maxEditDistance);
    final offset = maxD;
    final v = Int32List(2 * maxD + 1);
    final trace = <Int32List>[];

    for (var d = 0; d <= maxD; d++) {
      final slice = v.sublist(offset - d, offset + d + 1);
      onTraceRowLength?.call(slice.length);
      trace.add(slice);
      for (var k = -d; k <= d; k += 2) {
        final kIdx = k + offset;
        int x;
        if (k == -d || (k != d && v[kIdx - 1] < v[kIdx + 1])) {
          x = v[kIdx + 1];
        } else {
          x = v[kIdx - 1] + 1;
        }
        var y = x - k;
        while (x < n && y < m && a[x] == b[y]) {
          x++;
          y++;
        }
        v[kIdx] = x;
        if (x >= n && y >= m) {
          return _backtrackMyers(a, b, trace);
        }
      }
    }
    return null;
  }

  static List<_DiffOp> _backtrackMyers(
    List<String> a,
    List<String> b,
    List<Int32List> trace,
  ) {
    var x = a.length;
    var y = b.length;
    final reversedOps = <_DiffOp>[];

    for (var d = trace.length - 1; d >= 0; d--) {
      if (d == 0) {
        while (x > 0 && y > 0) {
          x--;
          y--;
          reversedOps.add(_DiffOp(DiffLineKind.context, a[x]));
        }
        continue;
      }

      final v = trace[d];
      final k = x - y;
      int prevK;
      if (k == -d || (k != d && v[k - 1 + d] < v[k + 1 + d])) {
        prevK = k + 1;
      } else {
        prevK = k - 1;
      }
      final prevX = v[prevK + d];
      final prevY = prevX - prevK;

      while (x > prevX && y > prevY) {
        x--;
        y--;
        reversedOps.add(_DiffOp(DiffLineKind.context, a[x]));
      }

      if (x == prevX) {
        y--;
        reversedOps.add(_DiffOp(DiffLineKind.added, b[y]));
      } else {
        x--;
        reversedOps.add(_DiffOp(DiffLineKind.removed, a[x]));
      }
    }

    return reversedOps.reversed.toList();
  }

  static List<DiffHunk> _buildHunks(
    List<DiffLine> allLines, {
    required int contextLines,
  }) {
    final safeContext = math.max(0, contextLines);
    final changeIndices = <int>[
      for (var i = 0; i < allLines.length; i++)
        if (allLines[i].kind != DiffLineKind.context) i,
    ];
    if (changeIndices.isEmpty) return const [];

    final ranges = <({int start, int end})>[];
    for (final idx in changeIndices) {
      final start = math.max(0, idx - safeContext);
      final end = math.min(allLines.length - 1, idx + safeContext);
      if (ranges.isEmpty || start > ranges.last.end + 1) {
        ranges.add((start: start, end: end));
      } else {
        ranges[ranges.length - 1] = (
          start: ranges.last.start,
          end: math.max(ranges.last.end, end),
        );
      }
    }

    final hunks = <DiffHunk>[];
    for (final range in ranges) {
      final slice = allLines.sublist(range.start, range.end + 1);
      int? firstOld;
      int? firstNew;
      var oldCount = 0;
      var newCount = 0;
      for (final line in slice) {
        if (line.oldLineNumber != null) {
          firstOld ??= line.oldLineNumber;
          oldCount++;
        }
        if (line.newLineNumber != null) {
          firstNew ??= line.newLineNumber;
          newCount++;
        }
      }
      hunks.add(
        DiffHunk(
          oldStart: firstOld ?? _inferLeadingLine(allLines, range.start, true),
          oldCount: oldCount,
          newStart: firstNew ?? _inferLeadingLine(allLines, range.start, false),
          newCount: newCount,
          lines: slice,
        ),
      );
    }
    return hunks;
  }

  static int _inferLeadingLine(
    List<DiffLine> allLines,
    int startIndex,
    bool oldSide,
  ) {
    for (var i = startIndex - 1; i >= 0; i--) {
      final n = oldSide ? allLines[i].oldLineNumber : allLines[i].newLineNumber;
      if (n != null) return n;
    }
    return 0;
  }
}

class _DiffOp {
  const _DiffOp(this.kind, this.text);

  final DiffLineKind kind;
  final String text;
}

/// Line-count-preserving masker for sensitive values (API keys, tokens,
/// passwords, and JSON `env` maps).
abstract final class SecretMasker {
  static const maskPlaceholder = '••••••••';

  static const _sensitiveKeyNames =
      r'(?:api[_-]?key|apikey|token|secret|password|passwd|authorization|access[_-]?key|private[_-]?key|credential|client[_-]?secret|bearer)';

  static final RegExp _sensitiveKeyPattern = RegExp(
    _sensitiveKeyNames,
    caseSensitive: false,
  );

  static final RegExp _jsonKvPattern = RegExp(
    r'^(\s*"((?:\\.|[^"\\])+)"\s*:\s*)"((?:\\.|[^"\\])*)"(\s*,?\s*)$',
  );
  static final RegExp _inlineSensitiveJsonKvPattern = RegExp(
    '("([^"]*$_sensitiveKeyNames[^"]*)"\\s*:\\s*)"((?:\\\\.|[^"\\\\])+)"',
    caseSensitive: false,
  );
  static final RegExp _inlineEnvStartPattern = RegExp(r'"env"\s*:\s*\{');
  static final RegExp _inlineAnyJsonStringKvPattern = RegExp(
    r'("(?:\\.|[^"\\])+"\s*:\s*)"((?:\\.|[^"\\])+)"',
  );
  static final RegExp _jsonEnvOpenPattern = RegExp(r'^\s*"env"\s*:\s*\{\s*$');
  static final RegExp _yamlOrTomlKvPattern = RegExp(
    r'^(\s*([A-Za-z0-9_.\-]+)\s*[:=]\s*)(["\x27]?)(.+?)(\3)\s*(#.*)?$',
  );

  static String maskSensitiveText(String relativePath, String content) {
    if (content.isEmpty) return content;

    final usesCrLf = content.contains('\r\n');
    final normalized = content.replaceAll('\r\n', '\n').replaceAll('\r', '\n');
    final hadTrailingNewline = normalized.endsWith('\n');
    final lines = normalized.split('\n');
    if (hadTrailingNewline && lines.isNotEmpty) {
      lines.removeLast();
    }

    final isJsonLike = relativePath.toLowerCase().endsWith('.json');
    var inJsonEnvBlock = false;
    var envBraceDepth = 0;

    final masked = <String>[];
    for (final line in lines) {
      if (isJsonLike) {
        if (!inJsonEnvBlock && _jsonEnvOpenPattern.hasMatch(line)) {
          inJsonEnvBlock = true;
          envBraceDepth = _braceDelta(line);
          if (envBraceDepth <= 0) {
            inJsonEnvBlock = false;
            envBraceDepth = 0;
          }
          masked.add(line);
          continue;
        }
        if (inJsonEnvBlock) {
          final kv = _jsonKvPattern.firstMatch(line);
          if (kv != null && (kv.group(3) ?? '').isNotEmpty) {
            masked.add('${kv.group(1)}"$maskPlaceholder"${kv.group(4)}');
          } else {
            masked.add(_maskInlineSensitiveJson(line));
          }
          envBraceDepth += _braceDelta(line);
          if (envBraceDepth <= 0) {
            inJsonEnvBlock = false;
            envBraceDepth = 0;
          }
          continue;
        }
      }

      final jsonKv = _jsonKvPattern.firstMatch(line);
      if (jsonKv != null) {
        final key = jsonKv.group(2) ?? '';
        final value = jsonKv.group(3) ?? '';
        if (_sensitiveKeyPattern.hasMatch(key) && value.isNotEmpty) {
          masked.add(
            '${jsonKv.group(1)}"$maskPlaceholder"${jsonKv.group(4)}',
          );
          continue;
        }
      }

      if (isJsonLike &&
          (_inlineEnvStartPattern.hasMatch(line) ||
              _inlineSensitiveJsonKvPattern.hasMatch(line))) {
        masked.add(_maskInlineSensitiveJson(line));
        continue;
      }

      final kv = _yamlOrTomlKvPattern.firstMatch(line);
      if (kv != null) {
        final key = kv.group(2) ?? '';
        final quote = kv.group(3) ?? '';
        final value = kv.group(4) ?? '';
        final comment = kv.group(6) ?? '';
        if (_sensitiveKeyPattern.hasMatch(key) &&
            value.isNotEmpty &&
            value != '{' &&
            value != '[') {
          final suffix = comment.isEmpty ? '' : ' $comment';
          masked.add('${kv.group(1)}$quote$maskPlaceholder$quote$suffix');
          continue;
        }
      }

      masked.add(line);
    }

    final separator = usesCrLf ? '\r\n' : '\n';
    final joined = masked.join(separator);
    return hadTrailingNewline ? '$joined$separator' : joined;
  }

  static String _maskInlineSensitiveJson(String line) {
    var updated = _maskInlineEnvBlocks(line);
    updated = updated.replaceAllMapped(
      _inlineSensitiveJsonKvPattern,
      (match) => '${match.group(1)}"$maskPlaceholder"',
    );
    return updated;
  }

  static String _maskInlineEnvBlocks(String line) {
    final buf = StringBuffer();
    var cursor = 0;
    while (cursor < line.length) {
      final match = _inlineEnvStartPattern.allMatches(line, cursor).firstOrNull;
      if (match == null) {
        buf.write(line.substring(cursor));
        break;
      }
      final matchStart = match.start;
      final openBraceIndex = match.end - 1;
      buf.write(line.substring(cursor, openBraceIndex + 1));

      var depth = 1;
      var inString = false;
      var escaped = false;
      var closeBraceIndex = -1;
      for (var i = openBraceIndex + 1; i < line.length; i++) {
        final code = line.codeUnitAt(i);
        if (escaped) {
          escaped = false;
          continue;
        }
        if (code == 92 && inString) {
          escaped = true;
          continue;
        }
        if (code == 34) {
          inString = !inString;
          continue;
        }
        if (inString) continue;
        if (code == 123) {
          depth++;
        } else if (code == 125) {
          depth--;
          if (depth == 0) {
            closeBraceIndex = i;
            break;
          }
        }
      }

      if (closeBraceIndex < 0) {
        final rest = line.substring(openBraceIndex + 1);
        buf.write(
          rest.replaceAllMapped(
            _inlineAnyJsonStringKvPattern,
            (kv) => '${kv.group(1)}"$maskPlaceholder"',
          ),
        );
        return buf.toString();
      }

      final inner = line.substring(openBraceIndex + 1, closeBraceIndex);
      buf.write(
        inner.replaceAllMapped(
          _inlineAnyJsonStringKvPattern,
          (kv) => '${kv.group(1)}"$maskPlaceholder"',
        ),
      );
      buf.write('}');
      cursor = closeBraceIndex + 1;
      if (cursor <= matchStart) break;
    }
    return buf.toString();
  }

  static int _braceDelta(String line) {
    var delta = 0;
    var inString = false;
    var escaped = false;
    for (var i = 0; i < line.length; i++) {
      final code = line.codeUnitAt(i);
      if (escaped) {
        escaped = false;
        continue;
      }
      if (code == 92 && inString) {
        // '\'
        escaped = true;
        continue;
      }
      if (code == 34) {
        // '"'
        inString = !inString;
        continue;
      }
      if (inString) continue;
      if (code == 123) delta++; // '{'
      if (code == 125) delta--; // '}'
    }
    return delta;
  }
}

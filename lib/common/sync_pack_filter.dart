import 'dart:io';

import 'package:path/path.dart' as p;

/// 跨同步、目录复制、备份和差异对比共用的打包过滤与 `.syncignore` 规则。
abstract final class SyncPackFilter {
  static const String ignoreFileName = '.syncignore';

  static const Set<String> skippedSegments = {
    'node_modules',
    '.data',
    '.git',
    '__pycache__',
    '.cache',
    '.venv',
    'venv',
    '.rpt2_cache',
    '.pytest_cache',
    '.mypy_cache',
  };

  static const Set<String> skippedBaseNames = {
    '.ds_store',
    'thumbs.db',
    'desktop.ini',
    'mcp.json',
    'mcp_config.json',
    'auth.json',
    'credentials.json',
    'accounts.json',
  };

  static const List<String> skippedSuffixes = ['.tmp', '.part', '.pyc', '.pyo'];

  static bool isAllowedDotEntry(String name) => name == ignoreFileName;

  static bool shouldSkipSegment(String name) =>
      skippedSegments.contains(name.toLowerCase());

  static bool shouldSkipFileName(String name) {
    final lower = name.toLowerCase();
    if (lower == '.env' || lower.startsWith('.env.')) return true;
    if (skippedBaseNames.contains(lower)) return true;
    for (final suffix in skippedSuffixes) {
      if (lower.endsWith(suffix)) return true;
    }
    return false;
  }

  static bool shouldSkipRelativePath(String relativePosixPath) {
    final normalized = relativePosixPath.replaceAll('\\', '/');
    if (normalized.isEmpty) return true;
    final segments = normalized.split('/').where((s) => s.isNotEmpty).toList();
    if (segments.isEmpty) return true;

    for (final seg in segments) {
      if (shouldSkipSegment(seg)) return true;
    }
    final base = segments.last;
    if (shouldSkipFileName(base)) return true;
    return false;
  }

  /// 在排除 `.syncignore` 本身的前提下判断相对路径段中是否包含隐藏条目。
  static bool hasDisallowedDotSegment(
    String relativePosixOrOs, {
    bool allowSyncIgnoreFile = false,
  }) {
    final parts = relativePosixOrOs
        .replaceAll('\\', '/')
        .split('/')
        .where((s) => s.isNotEmpty)
        .toList();
    if (parts.isEmpty) return false;
    for (var i = 0; i < parts.length; i++) {
      final part = parts[i];
      if (!part.startsWith('.')) continue;
      final isLast = i == parts.length - 1;
      if (allowSyncIgnoreFile && isLast && isAllowedDotEntry(part)) {
        continue;
      }
      return true;
    }
    return false;
  }
}

class _SyncIgnorePattern {
  const _SyncIgnorePattern({
    required this.regex,
    required this.directoryOnly,
    required this.anchored,
    required this.negated,
  });

  final RegExp regex;
  final bool directoryOnly;
  final bool anchored;
  final bool negated;

  bool matches(String relPosix, {required bool isDirectory}) {
    if (directoryOnly && !isDirectory) return false;
    final target = anchored ? relPosix : p.posix.basename(relPosix);
    return regex.hasMatch(target);
  }
}

/// 单个 `.syncignore` 文件解析出的规则集合。
class SyncIgnoreRules {
  const SyncIgnoreRules(this._patterns);

  static const SyncIgnoreRules empty = SyncIgnoreRules([]);

  final List<_SyncIgnorePattern> _patterns;

  bool get isEmpty => _patterns.isEmpty;

  static SyncIgnoreRules parse(String content) {
    final patterns = <_SyncIgnorePattern>[];
    for (final rawLine in content.split(RegExp(r'\r?\n'))) {
      var line = rawLine.trim();
      if (line.isEmpty || line.startsWith('#')) continue;
      line = line.replaceAll('\\', '/');

      var negated = false;
      if (line.startsWith('/!')) {
        line = line.substring(1);
      } else if (line.startsWith('!')) {
        negated = true;
        line = line.substring(1);
      }
      if (line.isEmpty) continue;

      var directoryOnly = false;
      if (line.endsWith('/')) {
        directoryOnly = true;
        line = line.replaceFirst(RegExp(r'/+$'), '');
      }
      if (line.isEmpty) continue;

      var anchored = false;
      if (line.startsWith('./')) {
        anchored = true;
        while (line.startsWith('./')) {
          line = line.substring(2);
        }
      }
      if (line.startsWith('/')) {
        anchored = true;
        line = line.replaceFirst(RegExp(r'^/+'), '');
      } else if (line.contains('/')) {
        anchored = true;
      }
      if (line.isEmpty) continue;

      patterns.add(
        _SyncIgnorePattern(
          regex: _globToRegExp(line),
          directoryOnly: directoryOnly,
          anchored: anchored,
          negated: negated,
        ),
      );
    }
    return SyncIgnoreRules(patterns);
  }

  static Future<SyncIgnoreRules> loadFromDirectory(Directory dir) async {
    final file = File(p.join(dir.path, SyncPackFilter.ignoreFileName));
    if (!await file.exists()) return empty;
    try {
      return parse(await file.readAsString());
    } catch (_) {
      return empty;
    }
  }

  static SyncIgnoreRules loadFromDirectorySync(Directory dir) {
    final file = File(p.join(dir.path, SyncPackFilter.ignoreFileName));
    if (!file.existsSync()) return empty;
    try {
      return parse(file.readAsStringSync());
    } catch (_) {
      return empty;
    }
  }

  bool matches(String relPosix, {required bool isDirectory}) =>
      matchResult(relPosix, isDirectory: isDirectory) ?? false;

  bool? matchResult(String relPosix, {required bool isDirectory}) {
    if (_patterns.isEmpty || relPosix.isEmpty) return null;
    final normalized = relPosix
        .replaceAll('\\', '/')
        .replaceAll(RegExp(r'^/+|/+$'), '');
    if (normalized.isEmpty) return null;
    if (p.posix.basename(normalized) == SyncPackFilter.ignoreFileName) {
      return false;
    }
    bool? result;
    for (final pattern in _patterns) {
      if (pattern.matches(normalized, isDirectory: isDirectory)) {
        result = !pattern.negated;
      }
    }
    return result;
  }

  static RegExp _globToRegExp(String pattern) {
    final buf = StringBuffer('^');
    var i = 0;
    while (i < pattern.length) {
      if (pattern.startsWith('**/', i)) {
        buf.write('(?:.*/)?');
        i += 3;
        continue;
      }
      if (pattern.startsWith('**', i)) {
        buf.write('.*');
        i += 2;
        continue;
      }
      final ch = pattern[i];
      if (ch == '*') {
        buf.write('[^/]*');
      } else if (ch == '?') {
        buf.write('[^/]');
      } else {
        buf.write(RegExp.escape(ch));
      }
      i += 1;
    }
    buf.write(r'$');
    return RegExp(buf.toString(), caseSensitive: false);
  }
}

class _SyncIgnoreLayer {
  const _SyncIgnoreLayer({required this.baseRelPosix, required this.rules});

  final String baseRelPosix;
  final SyncIgnoreRules rules;
}

/// 沿目录树向下传递的不可变 `.syncignore` 作用域链。
class SyncIgnoreScope {
  const SyncIgnoreScope._(this._layers);

  const SyncIgnoreScope.empty() : _layers = const [];

  final List<_SyncIgnoreLayer> _layers;

  Future<SyncIgnoreScope> enterDirectory(
    Directory dir,
    String dirRelPosix,
  ) async {
    final rules = await SyncIgnoreRules.loadFromDirectory(dir);
    return _withRules(rules, dirRelPosix);
  }

  SyncIgnoreScope enterDirectorySync(Directory dir, String dirRelPosix) {
    final rules = SyncIgnoreRules.loadFromDirectorySync(dir);
    return _withRules(rules, dirRelPosix);
  }

  SyncIgnoreScope _withRules(SyncIgnoreRules rules, String dirRelPosix) {
    if (rules.isEmpty) return this;
    final normalizedBase = dirRelPosix
        .replaceAll('\\', '/')
        .replaceAll(RegExp(r'^/+|/+$'), '');
    return SyncIgnoreScope._([
      ..._layers,
      _SyncIgnoreLayer(baseRelPosix: normalizedBase, rules: rules),
    ]);
  }

  /// Merges rules from another scope evaluated after `this` scope.
  SyncIgnoreScope mergeWith(SyncIgnoreScope other) {
    if (_layers.isEmpty) return other;
    if (other._layers.isEmpty) return this;
    return SyncIgnoreScope._([..._layers, ...other._layers]);
  }

  bool matches(String entryRelPosix, {required bool isDirectory}) {
    if (_layers.isEmpty) return false;
    final normalized = entryRelPosix
        .replaceAll('\\', '/')
        .replaceAll(RegExp(r'^/+|/+$'), '');
    if (normalized.isEmpty) return false;
    if (p.posix.basename(normalized) == SyncPackFilter.ignoreFileName) {
      return false;
    }
    var ignored = false;
    for (final layer in _layers) {
      final subRel = _relativeBelow(normalized, layer.baseRelPosix);
      if (subRel == null) continue;
      final hit = layer.rules.matchResult(subRel, isDirectory: isDirectory);
      if (hit != null) {
        ignored = hit;
      }
    }
    return ignored;
  }

  static String? _relativeBelow(String entryRelPosix, String baseRelPosix) {
    if (baseRelPosix.isEmpty) return entryRelPosix;
    if (entryRelPosix == baseRelPosix) return null;
    final prefix = '$baseRelPosix/';
    if (!entryRelPosix.startsWith(prefix)) return null;
    return entryRelPosix.substring(prefix.length);
  }
}

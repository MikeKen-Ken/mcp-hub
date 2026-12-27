import 'dart:io';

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
    'build',
    'out',
    'target',
    'site-packages',
    '.uv',
    '.pnpm-store',
    '.next',
    '.nuxt',
    '.turbo',
    '.parcel-cache',
    '.dart_tool',
    'coverage',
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
    'config.toml',
    'opencode.json',
    'opencode.jsonc',
  };

  static const List<String> skippedSuffixes = [
    '.tmp',
    '.part',
    '.pyc',
    '.pyo',
    '.key',
    '.pem',
    '.pfx',
    '.sqlite',
    '.db',
  ];

  static bool isAllowedDotEntry(String name) => name == ignoreFileName;

  static bool shouldSkipSegment(String name) =>
      skippedSegments.contains(name.toLowerCase());

  static bool isSensitiveFileName(String name) {
    final lower = name.toLowerCase();
    if (lower.startsWith('.env')) return true;
    if (lower.startsWith('credentials.') ||
        lower.startsWith('secrets.') ||
        lower.startsWith('secret.')) {
      return true;
    }
    if (lower == 'mcp.json' ||
        lower == 'mcp_config.json' ||
        lower == 'auth.json' ||
        lower == 'accounts.json' ||
        lower == 'config.toml' ||
        lower == 'opencode.json' ||
        lower == 'opencode.jsonc') {
      return true;
    }
    return lower.endsWith('.key') ||
        lower.endsWith('.pem') ||
        lower.endsWith('.pfx') ||
        lower.endsWith('.sqlite') ||
        lower.endsWith('.db');
  }

  static bool shouldSkipFileName(String name) {
    final lower = name.toLowerCase();
    if (lower.startsWith('.env')) return true;
    if (lower.startsWith('credentials.') ||
        lower.startsWith('secrets.') ||
        lower.startsWith('secret.')) {
      return true;
    }
    if (skippedBaseNames.contains(lower)) return true;
    for (final suffix in skippedSuffixes) {
      if (lower.endsWith(suffix)) return true;
    }
    return false;
  }

  static bool shouldSkipRelativePath(String relativePosixPath) {
    final normalized = relativePosixPath.contains('\\')
        ? relativePosixPath.replaceAll('\\', '/')
        : relativePosixPath;
    if (normalized.isEmpty) return true;
    var start = 0;
    String? lastSegment;
    final len = normalized.length;
    for (var i = 0; i <= len; i++) {
      if (i == len || normalized.codeUnitAt(i) == 47) {
        if (i > start) {
          final seg = normalized.substring(start, i);
          if (shouldSkipSegment(seg)) return true;
          lastSegment = seg;
        }
        start = i + 1;
      }
    }
    if (lastSegment == null) return true;
    return shouldSkipFileName(lastSegment);
  }

  /// 在排除 `.syncignore` 本身的前提下判断相对路径段中是否包含隐藏条目。
  static bool hasDisallowedDotSegment(
    String relativePosixOrOs, {
    bool allowSyncIgnoreFile = false,
  }) {
    final normalized = relativePosixOrOs.contains('\\')
        ? relativePosixOrOs.replaceAll('\\', '/')
        : relativePosixOrOs;
    if (normalized.isEmpty) return false;
    final len = normalized.length;
    var start = 0;
    for (var i = 0; i <= len; i++) {
      if (i == len || normalized.codeUnitAt(i) == 47) {
        if (i > start && normalized.codeUnitAt(start) == 46) {
          var hasMoreSegments = false;
          for (var j = i + 1; j < len; j++) {
            if (normalized.codeUnitAt(j) != 47) {
              hasMoreSegments = true;
              break;
            }
          }
          if (!allowSyncIgnoreFile ||
              hasMoreSegments ||
              normalized.substring(start, i) != ignoreFileName) {
            return true;
          }
        }
        start = i + 1;
      }
    }
    return false;
  }
}

String _normalizeRelPosix(String path) {
  final s = path.contains('\\') ? path.replaceAll('\\', '/') : path;
  var start = 0;
  var end = s.length;
  while (start < end && s.codeUnitAt(start) == 47) {
    start++;
  }
  while (end > start && s.codeUnitAt(end - 1) == 47) {
    end--;
  }
  if (start == 0 && end == s.length) return s;
  return s.substring(start, end);
}

String _posixBasename(String normalizedRelPosix) {
  final slash = normalizedRelPosix.lastIndexOf('/');
  return slash < 0
      ? normalizedRelPosix
      : normalizedRelPosix.substring(slash + 1);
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

  bool matches(String normalizedRelPosix, {required bool isDirectory}) {
    if (directoryOnly && !isDirectory) return false;
    final target = anchored
        ? normalizedRelPosix
        : _posixBasename(normalizedRelPosix);
    return regex.hasMatch(target);
  }
}

/// 单个 `.syncignore` 文件解析出的规则集合。
class SyncIgnoreRules {
  const SyncIgnoreRules(this._patterns);

  static const SyncIgnoreRules empty = SyncIgnoreRules([]);
  static final RegExp _lineBreakRe = RegExp(r'\r?\n');

  final List<_SyncIgnorePattern> _patterns;

  bool get isEmpty => _patterns.isEmpty;

  static SyncIgnoreRules parse(String content) {
    final patterns = <_SyncIgnorePattern>[];
    for (final rawLine in content.split(_lineBreakRe)) {
      var line = rawLine.trim();
      if (line.isEmpty || line.startsWith('#')) continue;
      if (line.contains('\\')) {
        line = line.replaceAll('\\', '/');
      }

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
        var end = line.length;
        while (end > 0 && line.codeUnitAt(end - 1) == 47) {
          end--;
        }
        line = line.substring(0, end);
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
        var start = 0;
        while (start < line.length && line.codeUnitAt(start) == 47) {
          start++;
        }
        line = line.substring(start);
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
    final file = File('${dir.path}${Platform.pathSeparator}${SyncPackFilter.ignoreFileName}');
    if (!await file.exists()) return empty;
    try {
      return parse(await file.readAsString());
    } catch (_) {
      return empty;
    }
  }

  static SyncIgnoreRules loadFromDirectorySync(Directory dir) {
    final file = File('${dir.path}${Platform.pathSeparator}${SyncPackFilter.ignoreFileName}');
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
    final normalized = _normalizeRelPosix(relPosix);
    if (normalized.isEmpty) return null;
    if (_posixBasename(normalized) == SyncPackFilter.ignoreFileName) {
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
    final normalizedBase = _normalizeRelPosix(dirRelPosix);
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
    final normalized = _normalizeRelPosix(entryRelPosix);
    if (normalized.isEmpty) return false;
    if (_posixBasename(normalized) == SyncPackFilter.ignoreFileName) {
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
    if (entryRelPosix.length <= baseRelPosix.length) return null;
    if (entryRelPosix.codeUnitAt(baseRelPosix.length) != 47) return null;
    if (!entryRelPosix.startsWith(baseRelPosix)) return null;
    return entryRelPosix.substring(baseRelPosix.length + 1);
  }
}

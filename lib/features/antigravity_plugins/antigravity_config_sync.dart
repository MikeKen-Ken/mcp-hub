import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../../services/mcp_paths.dart';

/// 本机 Antigravity 配置文件与插件数据路径集合。
class AntigravityConfigLayout {
  const AntigravityConfigLayout({
    required this.homeDir,
    required this.configJsonPath,
    required this.sidecarsDir,
    required this.pluginDataDir,
  });

  final String homeDir;
  final String configJsonPath;
  final String sidecarsDir;
  final String pluginDataDir;

  static AntigravityConfigLayout? desktopDefault() {
    final home = McpPaths.antigravityHomeDirectory;
    final configJson = McpPaths.antigravityConfigJsonPath;
    final sidecars = McpPaths.antigravitySidecarsPath;
    final pluginData = McpPaths.antigravityPluginDataPath;
    if (home == null ||
        configJson == null ||
        sidecars == null ||
        pluginData == null) {
      return null;
    }
    return AntigravityConfigLayout(
      homeDir: home,
      configJsonPath: configJson,
      sidecarsDir: sidecars,
      pluginDataDir: pluginData,
    );
  }
}

/// Antigravity 全局配置（`config.json`、`sidecars/`）与插件持久化数据
/// （`antigravity/plugin_data/`）的智能过滤、合并与无损部署。
///
/// 在缓存与 WebDAV 压缩包中统一放在保留点目录 `.antigravity-config/` 下，
/// 不干扰 `AntigravityPluginInfo.scanDirectory` 对插件目录的扫描。
abstract final class AntigravityConfigSync {
  static const bundleDirName = '.antigravity-config';
  static const configJsonRelative = 'config.json';
  static const sidecarsRelative = 'sidecars';
  static const pluginDataRelative = 'plugin_data';

  static const _sidecarExcludedDirs = {'node_modules', '.git', 'logs', 'tmp'};

  static const _pluginDataExcludedDirs = {
    'bin',
    'backups',
    'native-components',
    'runtime',
    'logs',
    'node_modules',
    '.git',
    'tmp',
  };

  static const _commonExcludedFileNames = {
    '.ds_store',
    'thumbs.db',
    'desktop.ini',
  };

  static const _pluginDataExcludedFileNames = {
    'accounts.json',
    'quota-samples.json',
    'account-timeline.json',
    'launcher-state.json',
    'relaunch-ack.json',
    'relaunch-state.json',
    'update-check.json',
  };

  static const _pluginDataExcludedSuffixes = [
    '.exe',
    '.dll',
    '.dylib',
    '.so',
    '.log',
    '-cache.json',
  ];

  static bool isSidecarExcluded(
    List<String> relativeSegments, {
    required bool isDirectory,
  }) => _isExcluded(
    relativeSegments,
    isDirectory: isDirectory,
    excludedDirs: _sidecarExcludedDirs,
    excludedFileNames: const {},
    excludedSuffixes: const ['.log'],
  );

  static bool isPluginDataExcluded(
    List<String> relativeSegments, {
    required bool isDirectory,
  }) => _isExcluded(
    relativeSegments,
    isDirectory: isDirectory,
    excludedDirs: _pluginDataExcludedDirs,
    excludedFileNames: _pluginDataExcludedFileNames,
    excludedSuffixes: _pluginDataExcludedSuffixes,
  );

  static bool _isExcluded(
    List<String> relativeSegments, {
    required bool isDirectory,
    required Set<String> excludedDirs,
    required Set<String> excludedFileNames,
    required List<String> excludedSuffixes,
  }) {
    if (relativeSegments.isEmpty) return false;
    final dirLimit = isDirectory
        ? relativeSegments.length
        : relativeSegments.length - 1;
    for (var i = 0; i < dirLimit; i++) {
      if (excludedDirs.contains(relativeSegments[i].toLowerCase())) {
        return true;
      }
    }
    if (isDirectory) return false;

    final fileName = relativeSegments.last.toLowerCase();
    if (_commonExcludedFileNames.contains(fileName) ||
        excludedFileNames.contains(fileName)) {
      return true;
    }
    for (final suffix in excludedSuffixes) {
      if (fileName.endsWith(suffix)) return true;
    }
    return false;
  }

  /// 是否存在可同步的本机配置或插件数据。
  static Future<bool> hasLocalConfig(AntigravityConfigLayout? layout) async {
    if (layout == null) return false;
    if (await File(layout.configJsonPath).exists()) return true;
    if (await _hasAnyIncludedFile(layout.sidecarsDir, isSidecarExcluded)) {
      return true;
    }
    return _hasAnyIncludedFile(layout.pluginDataDir, isPluginDataExcluded);
  }

  static Future<bool> _hasAnyIncludedFile(
    String dirPath,
    bool Function(List<String> segments, {required bool isDirectory}) isExcluded,
  ) async {
    final dir = Directory(dirPath);
    if (!await dir.exists()) return false;
    await for (final entity in dir.list(recursive: true, followLinks: false)) {
      if (entity is! File) continue;
      final rel = p.split(p.relative(entity.path, from: dir.path));
      if (!isExcluded(rel, isDirectory: false)) return true;
    }
    return false;
  }

  /// 导出/上传前剥离机器专属的 `userSettings.remoteControlHostname`。
  static String sanitizeConfigJsonForExport(String raw) {
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return raw;
      final root = _stringKeyMap(decoded);
      final userSettings = root['userSettings'];
      if (userSettings is Map) {
        final copy = _stringKeyMap(userSettings);
        copy.remove('remoteControlHostname');
        root['userSettings'] = copy;
      }
      return const JsonEncoder.withIndent('  ').convert(root);
    } catch (_) {
      return raw;
    }
  }

  /// 应用到目标机器时保留本地 `userSettings.remoteControlHostname`。
  static String applyConfigJsonToTarget({
    required String sourceRaw,
    String? existingTargetRaw,
  }) {
    if (existingTargetRaw == null || existingTargetRaw.trim().isEmpty) {
      return sourceRaw;
    }
    try {
      final incomingDecoded = jsonDecode(sourceRaw);
      final existingDecoded = jsonDecode(existingTargetRaw);
      if (incomingDecoded is! Map || existingDecoded is! Map) {
        return sourceRaw;
      }
      final incoming = _stringKeyMap(incomingDecoded);
      final existing = _stringKeyMap(existingDecoded);
      final existingSettings = existing['userSettings'];
      if (existingSettings is Map &&
          existingSettings.containsKey('remoteControlHostname')) {
        final nextSettings = incoming['userSettings'] is Map
            ? _stringKeyMap(incoming['userSettings'] as Map)
            : <String, dynamic>{};
        nextSettings['remoteControlHostname'] =
            existingSettings['remoteControlHostname'];
        incoming['userSettings'] = nextSettings;
      }
      return const JsonEncoder.withIndent('  ').convert(incoming);
    } catch (_) {
      return sourceRaw;
    }
  }

  /// 深度合并两份 `config.json`（保留双方不冲突的配置项，冲突键以 [incomingRaw] 为准）。
  static String mergeConfigJson({
    required String existingRaw,
    required String incomingRaw,
  }) {
    try {
      final existingDecoded = jsonDecode(existingRaw);
      final incomingDecoded = jsonDecode(incomingRaw);
      if (existingDecoded is! Map || incomingDecoded is! Map) {
        return incomingRaw;
      }
      final merged = _deepMergeMaps(
        _stringKeyMap(existingDecoded),
        _stringKeyMap(incomingDecoded),
      );
      return const JsonEncoder.withIndent('  ').convert(merged);
    } catch (_) {
      return incomingRaw;
    }
  }

  static Map<String, dynamic> _deepMergeMaps(
    Map<String, dynamic> base,
    Map<String, dynamic> incoming,
  ) {
    final result = Map<String, dynamic>.from(base);
    for (final entry in incoming.entries) {
      final prev = result[entry.key];
      final next = entry.value;
      if (prev is Map && next is Map) {
        result[entry.key] = _deepMergeMaps(
          _stringKeyMap(prev),
          _stringKeyMap(next),
        );
      } else {
        result[entry.key] = next;
      }
    }
    return result;
  }

  static Map<String, dynamic> _stringKeyMap(Map<dynamic, dynamic> raw) =>
      raw.map((key, value) => MapEntry(key.toString(), value));

  /// 把本机过滤后的 Antigravity 配置收集到 [targetConfigBundleDir]。
  static Future<int> collectToBundleDir({
    required AntigravityConfigLayout layout,
    required String targetConfigBundleDir,
  }) async {
    var copied = 0;
    final configFile = File(layout.configJsonPath);
    if (await configFile.exists()) {
      final dest = File(p.join(targetConfigBundleDir, configJsonRelative));
      await dest.parent.create(recursive: true);
      final sanitized = sanitizeConfigJsonForExport(
        await configFile.readAsString(),
      );
      await dest.writeAsString(sanitized, flush: true);
      copied += 1;
    }
    copied += await _copyFilteredDir(
      sourceDir: layout.sidecarsDir,
      targetDir: p.join(targetConfigBundleDir, sidecarsRelative),
      isExcluded: isSidecarExcluded,
    );
    copied += await _copyFilteredDir(
      sourceDir: layout.pluginDataDir,
      targetDir: p.join(targetConfigBundleDir, pluginDataRelative),
      isExcluded: isPluginDataExcluded,
    );
    return copied;
  }

  /// 将 [sourceConfigBundleDir] 合并到 [targetConfigBundleDir]（保留已有项，深度合并 `config.json`）。
  static Future<int> mergeIntoBundleDir({
    required String sourceConfigBundleDir,
    required String targetConfigBundleDir,
  }) async {
    final source = Directory(sourceConfigBundleDir);
    if (!await source.exists()) return 0;
    var written = 0;

    final srcConfig = File(p.join(sourceConfigBundleDir, configJsonRelative));
    if (await srcConfig.exists()) {
      final destConfig = File(p.join(targetConfigBundleDir, configJsonRelative));
      await destConfig.parent.create(recursive: true);
      final incoming = await srcConfig.readAsString();
      final next = await destConfig.exists()
          ? mergeConfigJson(
              existingRaw: await destConfig.readAsString(),
              incomingRaw: incoming,
            )
          : incoming;
      await destConfig.writeAsString(next, flush: true);
      written += 1;
    }

    written += await _copyFilteredDir(
      sourceDir: p.join(sourceConfigBundleDir, sidecarsRelative),
      targetDir: p.join(targetConfigBundleDir, sidecarsRelative),
      isExcluded: isSidecarExcluded,
    );
    written += await _copyFilteredDir(
      sourceDir: p.join(sourceConfigBundleDir, pluginDataRelative),
      targetDir: p.join(targetConfigBundleDir, pluginDataRelative),
      isExcluded: isPluginDataExcluded,
    );
    return written;
  }

  /// 将缓存中的 [sourceConfigBundleDir] 应用到本机（保留本机排除的二进制、凭据、缓存与 `remoteControlHostname`）。
  static Future<int> applyToLocal({
    required String sourceConfigBundleDir,
    required AntigravityConfigLayout layout,
  }) async {
    if (!await Directory(sourceConfigBundleDir).exists()) return 0;
    var written = 0;

    final cachedConfig = File(p.join(sourceConfigBundleDir, configJsonRelative));
    if (await cachedConfig.exists()) {
      final dest = File(layout.configJsonPath);
      await dest.parent.create(recursive: true);
      final existing = await dest.exists() ? await dest.readAsString() : null;
      final next = applyConfigJsonToTarget(
        sourceRaw: await cachedConfig.readAsString(),
        existingTargetRaw: existing,
      );
      await dest.writeAsString(next, flush: true);
      written += 1;
    }

    written += await _mirrorPreservingExcluded(
      sourceDir: p.join(sourceConfigBundleDir, sidecarsRelative),
      targetDir: layout.sidecarsDir,
      isExcluded: isSidecarExcluded,
    );
    written += await _mirrorPreservingExcluded(
      sourceDir: p.join(sourceConfigBundleDir, pluginDataRelative),
      targetDir: layout.pluginDataDir,
      isExcluded: isPluginDataExcluded,
    );
    return written;
  }

  /// 从备份还原时非破坏性合并到本机（保留本机多余设置、二进制、凭据与 `remoteControlHostname`）。
  static Future<int> mergeIntoLocal({
    required String sourceConfigBundleDir,
    required AntigravityConfigLayout layout,
  }) async {
    if (!await Directory(sourceConfigBundleDir).exists()) return 0;
    var written = 0;

    final srcConfig = File(p.join(sourceConfigBundleDir, configJsonRelative));
    if (await srcConfig.exists()) {
      final dest = File(layout.configJsonPath);
      await dest.parent.create(recursive: true);
      final incoming = await srcConfig.readAsString();
      final next = await dest.exists()
          ? applyConfigJsonToTarget(
              sourceRaw: mergeConfigJson(
                existingRaw: await dest.readAsString(),
                incomingRaw: incoming,
              ),
              existingTargetRaw: await dest.readAsString(),
            )
          : incoming;
      await dest.writeAsString(next, flush: true);
      written += 1;
    }

    written += await _copyFilteredDir(
      sourceDir: p.join(sourceConfigBundleDir, sidecarsRelative),
      targetDir: layout.sidecarsDir,
      isExcluded: isSidecarExcluded,
    );
    written += await _copyFilteredDir(
      sourceDir: p.join(sourceConfigBundleDir, pluginDataRelative),
      targetDir: layout.pluginDataDir,
      isExcluded: isPluginDataExcluded,
    );
    return written;
  }

  /// 遍历按规则过滤后的本机配置与插件数据，供备份指纹计算使用。
  static Future<void> visitFilteredFiles({
    required AntigravityConfigLayout layout,
    required String zipPrefix,
    required Future<void> Function(String zipPath, List<int> bytes) onEntry,
  }) async {
    final configFile = File(layout.configJsonPath);
    if (await configFile.exists()) {
      final sanitized = sanitizeConfigJsonForExport(
        await configFile.readAsString(),
      );
      await onEntry(
        '$zipPrefix/$bundleDirName/$configJsonRelative',
        utf8.encode(sanitized),
      );
    }

    for (final spec in [
      (
        dirPath: layout.sidecarsDir,
        relPrefix: '$zipPrefix/$bundleDirName/$sidecarsRelative',
        isExcluded: isSidecarExcluded,
      ),
      (
        dirPath: layout.pluginDataDir,
        relPrefix: '$zipPrefix/$bundleDirName/$pluginDataRelative',
        isExcluded: isPluginDataExcluded,
      ),
    ]) {
      final dir = Directory(spec.dirPath);
      if (!await dir.exists()) continue;
      final files = <({String relPosix, File file})>[];
      await for (final entity in dir.list(recursive: true, followLinks: false)) {
        if (entity is! File) continue;
        final relParts = p.split(p.relative(entity.path, from: dir.path));
        if (spec.isExcluded(relParts, isDirectory: false)) continue;
        files.add((relPosix: p.posix.joinAll(relParts), file: entity));
      }
      files.sort((a, b) => a.relPosix.compareTo(b.relPosix));
      for (final item in files) {
        await onEntry(
          '${spec.relPrefix}/${item.relPosix}',
          await item.file.readAsBytes(),
        );
      }
    }
  }

  static Future<int> _copyFilteredDir({
    required String sourceDir,
    required String targetDir,
    required bool Function(List<String> segments, {required bool isDirectory})
    isExcluded,
  }) async {
    final source = Directory(sourceDir);
    if (!await source.exists()) return 0;

    var copied = 0;
    await for (final entity in source.list(recursive: true, followLinks: false)) {
      if (entity is! File) continue;
      final relParts = p.split(p.relative(entity.path, from: source.path));
      if (isExcluded(relParts, isDirectory: false)) continue;
      final dest = File(p.joinAll([targetDir, ...relParts]));
      await dest.parent.create(recursive: true);
      await entity.copy(dest.path);
      copied += 1;
    }
    return copied;
  }

  static Future<int> _mirrorPreservingExcluded({
    required String sourceDir,
    required String targetDir,
    required bool Function(List<String> segments, {required bool isDirectory})
    isExcluded,
  }) async {
    final source = Directory(sourceDir);
    if (!await source.exists()) return 0;

    await Directory(targetDir).create(recursive: true);
    final copied = await _copyFilteredDir(
      sourceDir: sourceDir,
      targetDir: targetDir,
      isExcluded: isExcluded,
    );
    await _pruneExtrasPreservingExcluded(
      currentSourceDir: sourceDir,
      currentTargetDir: targetDir,
      targetRoot: targetDir,
      isExcluded: isExcluded,
    );
    return copied;
  }

  static Future<void> _pruneExtrasPreservingExcluded({
    required String currentSourceDir,
    required String currentTargetDir,
    required String targetRoot,
    required bool Function(List<String> segments, {required bool isDirectory})
    isExcluded,
  }) async {
    final target = Directory(currentTargetDir);
    if (!await target.exists()) return;

    await for (final entity in target.list(followLinks: false)) {
      final name = p.basename(entity.path);
      final relParts = p.split(p.relative(entity.path, from: targetRoot));
      final isDir = entity is Directory;
      if (isExcluded(relParts, isDirectory: isDir)) continue;

      final counterpart = p.join(currentSourceDir, name);
      if (isDir) {
        if (!await Directory(counterpart).exists()) {
          if (!await _containsExcludedDescendant(
            dir: entity,
            targetRoot: targetRoot,
            isExcluded: isExcluded,
          )) {
            await entity.delete(recursive: true);
          } else {
            await _deleteNonExcludedInside(
              dir: entity,
              targetRoot: targetRoot,
              isExcluded: isExcluded,
            );
          }
        } else {
          await _pruneExtrasPreservingExcluded(
            currentSourceDir: counterpart,
            currentTargetDir: entity.path,
            targetRoot: targetRoot,
            isExcluded: isExcluded,
          );
        }
      } else if (entity is File) {
        if (!await File(counterpart).exists()) {
          await entity.delete();
        }
      }
    }
  }

  static Future<bool> _containsExcludedDescendant({
    required Directory dir,
    required String targetRoot,
    required bool Function(List<String> segments, {required bool isDirectory})
    isExcluded,
  }) async {
    await for (final entity in dir.list(recursive: true, followLinks: false)) {
      final relParts = p.split(p.relative(entity.path, from: targetRoot));
      if (isExcluded(relParts, isDirectory: entity is Directory)) return true;
    }
    return false;
  }

  static Future<void> _deleteNonExcludedInside({
    required Directory dir,
    required String targetRoot,
    required bool Function(List<String> segments, {required bool isDirectory})
    isExcluded,
  }) async {
    await for (final entity in dir.list(followLinks: false)) {
      final relParts = p.split(p.relative(entity.path, from: targetRoot));
      final isDir = entity is Directory;
      if (isExcluded(relParts, isDirectory: isDir)) continue;
      if (isDir) {
        if (!await _containsExcludedDescendant(
          dir: entity,
          targetRoot: targetRoot,
          isExcluded: isExcluded,
        )) {
          await entity.delete(recursive: true);
        } else {
          await _deleteNonExcludedInside(
            dir: entity,
            targetRoot: targetRoot,
            isExcluded: isExcluded,
          );
        }
      } else if (entity is File) {
        await entity.delete();
      }
    }
  }
}

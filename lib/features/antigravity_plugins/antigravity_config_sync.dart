import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:path/path.dart' as p;

import '../../common/portable_json.dart';
import '../../common/pruned_dir_walker.dart';
import '../../common/resilient_file_ops.dart';
import '../../common/sync_pack_filter.dart';
import '../../services/mcp_paths.dart';
import '../../webdav/zip_directory_codec.dart';
import 'antigravity_diff_sync.dart';

/// Byte-level diff summary between cached `.antigravity-config` and local host.
class AntigravityConfigDiffSummary {
  const AntigravityConfigDiffSummary({
    this.configJsonChanged = false,
    this.nextConfigJson,
    this.sidecarsDiff = FileDiffPlan.empty,
    this.pluginDataDiff = FileDiffPlan.empty,
  });

  static const empty = AntigravityConfigDiffSummary();

  final bool configJsonChanged;
  final String? nextConfigJson;
  final FileDiffPlan sidecarsDiff;
  final FileDiffPlan pluginDataDiff;

  bool get hasChanges =>
      configJsonChanged || sidecarsDiff.hasChanges || pluginDataDiff.hasChanges;
}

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
    'staging',
    'jobs',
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
    'update-state.json',
    'device.json',
  };

  static const _pluginDataExcludedSuffixes = [
    '.exe',
    '.dll',
    '.dylib',
    '.so',
    '.log',
    '.jsonl',
    '-cache.json',
    '-snapshots.json',
  ];

  // Match only derivatives of excluded local data. Keep user settings backups.
  static final _localDataArtifacts = RegExp(
    r'(?:-(?:cache|snapshots)\.json(?:\.migrated)?\.bak(?:\.\d+)?'
    r'|\.(?:sqlite|db)-(?:wal|shm|journal))$',
    caseSensitive: false,
  );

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
  }) {
    if (!isDirectory &&
        relativeSegments.isNotEmpty &&
        _localDataArtifacts.hasMatch(relativeSegments.last)) {
      return true;
    }
    return _isExcluded(
      relativeSegments,
      isDirectory: isDirectory,
      excludedDirs: _pluginDataExcludedDirs,
      excludedFileNames: _pluginDataExcludedFileNames,
      excludedSuffixes: _pluginDataExcludedSuffixes,
    );
  }

  static bool _isExcluded(
    List<String> relativeSegments, {
    required bool isDirectory,
    required Set<String> excludedDirs,
    required Set<String> excludedFileNames,
    required List<String> excludedSuffixes,
  }) {
    if (!isDirectory &&
        relativeSegments.isNotEmpty &&
        SyncPackFilter.shouldSkipFileName(relativeSegments.last)) {
      return true;
    }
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
  static Future<bool> hasLocalConfig(AntigravityConfigLayout? layout) {
    if (layout == null) return Future.value(false);
    final configJsonPath = layout.configJsonPath;
    final sidecarsDir = layout.sidecarsDir;
    final pluginDataDir = layout.pluginDataDir;
    return Isolate.run(() {
      if (File(configJsonPath).existsSync()) return true;
      if (PrunedDirWalker.hasAnyIncludedFileSync(
        dirPath: sidecarsDir,
        isExcluded: isSidecarExcluded,
      )) {
        return true;
      }
      return PrunedDirWalker.hasAnyIncludedFileSync(
        dirPath: pluginDataDir,
        isExcluded: isPluginDataExcluded,
      );
    });
  }

  /// 导出/上传前剥离机器专属的 `userSettings.remoteControlHostname`。
  static String sanitizeConfigJsonForExport(String raw) {
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) {
        throw const FormatException('Invalid Antigravity config');
      }
      PortableJson.filter(decoded, const <String, dynamic>{});
      return const JsonEncoder.withIndent('  ').convert(decoded);
    } on FormatException {
      throw const FormatException('Invalid Antigravity config');
    }
  }

  /// 应用到目标机器时保留本地 `userSettings.remoteControlHostname`。
  static String applyConfigJsonToTarget({
    required String sourceRaw,
    String? existingTargetRaw,
  }) {
    final incoming = jsonDecode(sourceRaw);
    final existing =
        existingTargetRaw == null || existingTargetRaw.trim().isEmpty
        ? <String, dynamic>{}
        : jsonDecode(existingTargetRaw);
    if (incoming is! Map || existing is! Map) {
      throw const FormatException('Invalid Antigravity config');
    }
    PortableJson.filter(incoming, existing);
    return const JsonEncoder.withIndent('  ').convert(incoming);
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
      try {
        final dest = File(p.join(targetConfigBundleDir, configJsonRelative));
        final sanitized = sanitizeConfigJsonForExport(
          await configFile.readAsString(),
        );
        await ResilientFileOps.writeStringAtomic(dest, sanitized);
        copied += 1;
      } on FormatException catch (error) {
        debugPrint('跳过语法无效的 Antigravity config.json：$error');
      }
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

  /// 直接收集可打包条目到内存列表，避免先全量拷贝到 staging 临时目录。
  static Future<List<ZipSourceEntry>> collectBundleEntries({
    required AntigravityConfigLayout layout,
    String bundlePrefix = bundleDirName,
  }) {
    final configJsonPath = layout.configJsonPath;
    final sidecarsDir = layout.sidecarsDir;
    final pluginDataDir = layout.pluginDataDir;
    return Isolate.run(() {
      final entries = <ZipSourceEntry>[];
      final configFile = File(configJsonPath);
      if (configFile.existsSync()) {
        try {
          final sanitized = sanitizeConfigJsonForExport(
            configFile.readAsStringSync(),
          );
          entries.add(
            ZipSourceEntry(
              relativePath: '$bundlePrefix/$configJsonRelative',
              bytes: Uint8List.fromList(utf8.encode(sanitized)),
            ),
          );
        } on FormatException catch (error) {
          debugPrint('跳过语法无效的 Antigravity config.json：$error');
        }
      }
      for (final item in PrunedDirWalker.collectFilesSync(
        rootDir: sidecarsDir,
        isExcluded: isSidecarExcluded,
      )) {
        entries.add(
          ZipSourceEntry(
            relativePath:
                '$bundlePrefix/$sidecarsRelative/${item.relativePosix}',
            filePath: item.filePath,
          ),
        );
      }
      for (final item in PrunedDirWalker.collectFilesSync(
        rootDir: pluginDataDir,
        isExcluded: isPluginDataExcluded,
      )) {
        entries.add(
          ZipSourceEntry(
            relativePath:
                '$bundlePrefix/$pluginDataRelative/${item.relativePosix}',
            filePath: item.filePath,
          ),
        );
      }
      entries.sort((a, b) => a.relativePath.compareTo(b.relativePath));
      return entries;
    });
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
      final destConfig = File(
        p.join(targetConfigBundleDir, configJsonRelative),
      );
      final incoming = await srcConfig.readAsString();
      final next = await destConfig.exists()
          ? mergeConfigJson(
              existingRaw: await destConfig.readAsString(),
              incomingRaw: incoming,
            )
          : incoming;
      await ResilientFileOps.writeStringAtomic(destConfig, next);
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

  /// 对比缓存配置包与本机差异，供增量部署与冷/热分层判断使用。
  static Future<AntigravityConfigDiffSummary> inspectLocalDiff({
    required String sourceConfigBundleDir,
    required AntigravityConfigLayout layout,
  }) async {
    if (!await Directory(sourceConfigBundleDir).exists()) {
      return AntigravityConfigDiffSummary.empty;
    }

    var configChanged = false;
    String? nextConfigJson;
    final cachedConfig = File(
      p.join(sourceConfigBundleDir, configJsonRelative),
    );
    if (await cachedConfig.exists()) {
      final dest = File(layout.configJsonPath);
      try {
        final existing = await dest.exists() ? await dest.readAsString() : null;
        final candidate = applyConfigJsonToTarget(
          sourceRaw: await cachedConfig.readAsString(),
          existingTargetRaw: existing,
        );
        if (existing == null || !_configContentEquals(existing, candidate)) {
          configChanged = true;
          nextConfigJson = candidate;
        }
      } on FormatException catch (error) {
        debugPrint('跳过语法无效的 Antigravity config.json 对比：$error');
      }
    }

    final sidecarsSrc = p.join(sourceConfigBundleDir, sidecarsRelative);
    final sidecarsDiff = await AntigravityDiffSync.computeDirectoryDiff(
      sourceDir: sidecarsSrc,
      targetDir: layout.sidecarsDir,
      isExcluded: isSidecarExcluded,
    );

    final pluginDataSrc = p.join(sourceConfigBundleDir, pluginDataRelative);
    final pluginDataDiff = await AntigravityDiffSync.computeDirectoryDiff(
      sourceDir: pluginDataSrc,
      targetDir: layout.pluginDataDir,
      isExcluded: isPluginDataExcluded,
    );

    return AntigravityConfigDiffSummary(
      configJsonChanged: configChanged,
      nextConfigJson: nextConfigJson,
      sidecarsDiff: sidecarsDiff,
      pluginDataDiff: pluginDataDiff,
    );
  }

  /// 按 [diff] 增量应用配置，逐项捕获文件占用与权限错误并返回详细诊断。
  static Future<DiffApplyReport> applyDiffToLocal({
    required String sourceConfigBundleDir,
    required AntigravityConfigLayout layout,
    required AntigravityConfigDiffSummary diff,
    required bool antigravityRunning,
  }) async {
    if (!diff.hasChanges) return const DiffApplyReport();

    var written = 0;
    var deleted = 0;
    var unchanged =
        diff.sidecarsDiff.unchangedCount + diff.pluginDataDiff.unchangedCount;
    final failures = <String>[];

    if (diff.configJsonChanged && diff.nextConfigJson != null) {
      final dest = File(layout.configJsonPath);
      try {
        await ResilientFileOps.writeStringAtomic(
          dest,
          diff.nextConfigJson!,
          delaysMs: ResilientFileOps.fastLockRetryDelaysMs,
        );
        written += 1;
      } catch (error) {
        failures.add(
          AntigravityDiffSync.describeApplyError(
            error,
            itemLabel: 'Antigravity 配置',
            relativePath: configJsonRelative,
            antigravityRunning: antigravityRunning,
          ),
        );
      }
    }

    if (diff.sidecarsDiff.hasChanges) {
      final report = await AntigravityDiffSync.applyDirectoryDiff(
        sourceDir: p.join(sourceConfigBundleDir, sidecarsRelative),
        targetDir: layout.sidecarsDir,
        plan: diff.sidecarsDiff,
        itemLabel: sidecarsRelative,
        antigravityRunning: antigravityRunning,
      );
      written += report.writtenFiles;
      deleted += report.deletedFiles;
      failures.addAll(report.failures);
    }

    if (diff.pluginDataDiff.hasChanges) {
      final report = await AntigravityDiffSync.applyDirectoryDiff(
        sourceDir: p.join(sourceConfigBundleDir, pluginDataRelative),
        targetDir: layout.pluginDataDir,
        plan: diff.pluginDataDiff,
        itemLabel: pluginDataRelative,
        antigravityRunning: antigravityRunning,
      );
      written += report.writtenFiles;
      deleted += report.deletedFiles;
      failures.addAll(report.failures);
    }

    return DiffApplyReport(
      writtenFiles: written,
      deletedFiles: deleted,
      unchangedFiles: unchanged,
      failures: failures,
    );
  }

  /// 将缓存中的 [sourceConfigBundleDir] 应用到本机（保留本机排除的二进制、凭据、缓存与 `remoteControlHostname`）。
  static Future<int> applyToLocal({
    required String sourceConfigBundleDir,
    required AntigravityConfigLayout layout,
  }) async {
    final diff = await inspectLocalDiff(
      sourceConfigBundleDir: sourceConfigBundleDir,
      layout: layout,
    );
    if (!diff.hasChanges) return 0;
    final report = await applyDiffToLocal(
      sourceConfigBundleDir: sourceConfigBundleDir,
      layout: layout,
      diff: diff,
      antigravityRunning: false,
    );
    if (!report.ok) {
      throw FileSystemException(report.failures.join('；'), layout.homeDir);
    }
    return report.appliedFiles;
  }

  static bool _configContentEquals(String a, String b) {
    if (a.trim() == b.trim()) return true;
    try {
      return _jsonDeepEquals(jsonDecode(a), jsonDecode(b));
    } catch (_) {
      return false;
    }
  }

  static bool _jsonDeepEquals(Object? a, Object? b) {
    if (identical(a, b)) return true;
    if (a is Map && b is Map) {
      if (a.length != b.length) return false;
      for (final entry in a.entries) {
        if (!b.containsKey(entry.key)) return false;
        if (!_jsonDeepEquals(entry.value, b[entry.key])) return false;
      }
      return true;
    }
    if (a is List && b is List) {
      if (a.length != b.length) return false;
      for (var i = 0; i < a.length; i++) {
        if (!_jsonDeepEquals(a[i], b[i])) return false;
      }
      return true;
    }
    return a == b;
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
      try {
        final incoming = await srcConfig.readAsString();
        String? existingRaw;
        if (await dest.exists()) {
          existingRaw = await dest.readAsString();
        }
        final next = existingRaw != null
            ? applyConfigJsonToTarget(
                sourceRaw: mergeConfigJson(
                  existingRaw: existingRaw,
                  incomingRaw: incoming,
                ),
                existingTargetRaw: existingRaw,
              )
            : incoming;
        await ResilientFileOps.writeStringAtomic(dest, next);
        written += 1;
      } on FormatException catch (error) {
        debugPrint('跳过语法无效的 Antigravity config.json 合并：$error');
      }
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
    final configJsonPath = layout.configJsonPath;
    final sidecarsDir = layout.sidecarsDir;
    final pluginDataDir = layout.pluginDataDir;
    final collected = await Isolate.run(() {
      Uint8List? configBytes;
      final configFile = File(configJsonPath);
      if (configFile.existsSync()) {
        try {
          final sanitized = sanitizeConfigJsonForExport(
            configFile.readAsStringSync(),
          );
          configBytes = Uint8List.fromList(utf8.encode(sanitized));
        } on FormatException catch (error) {
          debugPrint('跳过语法无效的 Antigravity config.json：$error');
        }
      }
      final sidecars = PrunedDirWalker.collectFilesSync(
        rootDir: sidecarsDir,
        isExcluded: isSidecarExcluded,
        sortByRelativePath: true,
      );
      final pluginData = PrunedDirWalker.collectFilesSync(
        rootDir: pluginDataDir,
        isExcluded: isPluginDataExcluded,
        sortByRelativePath: true,
      );
      return (
        configBytes: configBytes,
        sidecars: sidecars,
        pluginData: pluginData,
      );
    });

    if (collected.configBytes != null) {
      await onEntry(
        '$zipPrefix/$bundleDirName/$configJsonRelative',
        collected.configBytes!,
      );
    }
    for (final item in collected.sidecars) {
      await onEntry(
        '$zipPrefix/$bundleDirName/$sidecarsRelative/${item.relativePosix}',
        await File(item.filePath).readAsBytes(),
      );
    }
    for (final item in collected.pluginData) {
      await onEntry(
        '$zipPrefix/$bundleDirName/$pluginDataRelative/${item.relativePosix}',
        await File(item.filePath).readAsBytes(),
      );
    }
  }

  static Future<int> _copyFilteredDir({
    required String sourceDir,
    required String targetDir,
    required bool Function(List<String> segments, {required bool isDirectory})
    isExcluded,
  }) => PrunedDirWalker.copyFilteredDirectory(
    sourceDir: sourceDir,
    targetDir: targetDir,
    useSyncPackFilter: false,
    useSyncIgnore: false,
    isExcluded: isExcluded,
  );
}

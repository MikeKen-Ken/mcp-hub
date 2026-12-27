import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../../common/agent_platforms.dart';
import '../../common/app_locale.dart';
import '../../common/package_time.dart';
import '../../common/pruned_dir_walker.dart';
import '../../common/resilient_file_ops.dart';
import '../../models/mcp_server_entry.dart';
import '../../services/mcp_paths.dart';
import '../../webdav/zip_package_meta.dart';
import '../antigravity_plugins/antigravity_plugins.dart';
import '../config_backup/config_backup.dart';
import '../skill_sync/agent_resource_kind.dart';
import '../skill_sync/convert/cursor_rule_markdown.dart';
import '../skill_sync/cursor_hooks_bundle.dart';
import '../skill_sync/skill_target.dart';
import 'diff_models.dart';
import 'diff_zip_snapshot_store.dart';
import 'line_diff_engine.dart';
import 'sync_baseline_store.dart';

/// Computes file-level and line-level diffs across three modes:
/// 1) Uncommitted local edits vs last sync baseline,
/// 2) Pending Apply preview (live folders vs local Hub cache),
/// 3) Backup archive comparisons + single-file restore.
class ChangeDiffService extends ChangeNotifier {
  ChangeDiffService({
    required this._loadServers,
    ConfigBackupService? backupService,
    SyncBaselineStore? baselineStore,
    String? Function()? backupDirectoryProvider,
    String? Function()? baselineZipPathProvider,
    String? Function(AgentResourceKind resource, SkillTarget target)?
    liveResourcePathProvider,
    String? Function(AgentResourceKind resource, SkillTarget target)?
    cacheResourcePathProvider,
    CursorHooksLayout? Function()? cursorHooksLayoutProvider,
    CursorHooksLayout? Function()? legacyCursorHooksLayoutProvider,
    String? Function()? codexAgentsMdPathProvider,
    String? Function()? antigravityPluginsPathProvider,
    String? Function()? antigravityPluginsCachePathProvider,
    AntigravityConfigLayout? Function()? antigravityConfigLayoutProvider,
  }) : _backupService = backupService ?? ConfigBackupService(),
       _backupDirectoryProvider = backupDirectoryProvider ?? (() => null),
       _liveResourcePathProvider =
           liveResourcePathProvider ?? AgentPlatforms.localResourcePath,
       _cacheResourcePathProvider =
           cacheResourcePathProvider ??
           ((resource, target) =>
               AgentPlatforms.of(target).cacheResourcePath(resource)),
       _cursorHooksLayoutProvider =
           cursorHooksLayoutProvider ?? CursorHooksLayout.antigravityUser,
       _legacyCursorHooksLayoutProvider =
           legacyCursorHooksLayoutProvider ?? CursorHooksLayout.cursorUser,
       _codexAgentsMdPathProvider =
           codexAgentsMdPathProvider ?? (() => McpPaths.codexAgentsMdPath),
       _antigravityPluginsPathProvider =
           antigravityPluginsPathProvider ??
           (() => McpPaths.antigravityPluginsPath),
       _antigravityPluginsCachePathProvider =
           antigravityPluginsCachePathProvider ??
           (() => McpPaths.antigravityPluginsCachePath),
       _antigravityConfigLayoutProvider =
           antigravityConfigLayoutProvider ??
           (antigravityPluginsPathProvider != null
               ? (() => null)
               : AntigravityConfigLayout.desktopDefault) {
    _baselineStore =
        baselineStore ??
        SyncBaselineStore(
          backupService: _backupService,
          baselineZipPathProvider: baselineZipPathProvider,
        );
  }

  static const int maxTextDiffBytes = 512 * 1024;

  static const Set<String> _binaryExtensions = {
    '.exe',
    '.dll',
    '.so',
    '.dylib',
    '.node',
    '.zip',
    '.gz',
    '.tar',
    '.7z',
    '.png',
    '.jpg',
    '.jpeg',
    '.gif',
    '.webp',
    '.ico',
    '.bmp',
    '.pdf',
    '.woff',
    '.woff2',
    '.ttf',
    '.otf',
    '.sqlite',
    '.db',
    '.bin',
    '.wasm',
  };

  final Future<List<McpServerEntry>> Function() _loadServers;
  final ConfigBackupService _backupService;
  late final SyncBaselineStore _baselineStore;
  final String? Function() _backupDirectoryProvider;
  final String? Function(AgentResourceKind resource, SkillTarget target)
  _liveResourcePathProvider;
  final String? Function(AgentResourceKind resource, SkillTarget target)
  _cacheResourcePathProvider;
  final CursorHooksLayout? Function() _cursorHooksLayoutProvider;
  final CursorHooksLayout? Function() _legacyCursorHooksLayoutProvider;
  final String? Function() _codexAgentsMdPathProvider;
  final String? Function() _antigravityPluginsPathProvider;
  final String? Function() _antigravityPluginsCachePathProvider;
  final AntigravityConfigLayout? Function() _antigravityConfigLayoutProvider;

  int uncommittedChangeCount = 0;
  bool hasSyncBaseline = false;
  DateTime? lastBaselineAt;
  bool loading = false;
  bool _disposed = false;
  int _baselineEpoch = 0;
  final DiffZipSnapshotStore _snapshotStore = DiffZipSnapshotStore();
  Future<void>? _badgeInFlight;
  bool _badgeRerun = false;
  Timer? _badgeDebounceTimer;

  void scheduleUncommittedBadgeRefresh({
    Duration delay = const Duration(milliseconds: 200),
  }) {
    if (_disposed) return;
    _badgeDebounceTimer?.cancel();
    _badgeDebounceTimer = Timer(delay, () {
      _badgeDebounceTimer = null;
      if (!_disposed) {
        unawaited(refreshUncommittedBadge());
      }
    });
  }

  Future<void> refreshUncommittedBadge() {
    _badgeDebounceTimer?.cancel();
    _badgeDebounceTimer = null;
    final active = _badgeInFlight;
    if (active != null) {
      _badgeRerun = true;
      return active;
    }
    final future = _runBadgeRefresh();
    _badgeInFlight = future;
    return future;
  }

  Future<void> _runBadgeRefresh() async {
    try {
      do {
        _badgeRerun = false;
        final prevHas = hasSyncBaseline;
        final prevCount = uncommittedChangeCount;
        final prevAt = lastBaselineAt;
        try {
          await computeUncommittedDiff(silent: true);
        } catch (error) {
          debugPrint('刷新未上传变更计数失败: $error');
        }
        if (prevHas != hasSyncBaseline ||
            prevCount != uncommittedChangeCount ||
            prevAt != lastBaselineAt) {
          _safeNotify();
        }
      } while (_badgeRerun && !_disposed);
    } finally {
      _badgeInFlight = null;
    }
  }

  Future<ConfigBackupResult> captureSyncBaseline() async {
    final captureEpoch = ++_baselineEpoch;
    final servers = await _loadServers();
    final result = await _baselineStore.capture(servers: servers);
    if (result.ok) {
      final baselinePath = _baselineStore.zipPath;
      if (baselinePath != null) {
        _snapshotStore.invalidateZip(baselinePath);
      }
    }
    if (result.ok && captureEpoch == _baselineEpoch) {
      _baselineEpoch++;
      hasSyncBaseline = true;
      lastBaselineAt = DateTime.now().toUtc();
      uncommittedChangeCount = 0;
      _safeNotify();
    }
    return result;
  }

  Future<DiffSummary> computeUncommittedDiff({bool silent = false}) async {
    if (!silent) _setLoading(true);
    final startEpoch = _baselineEpoch;
    try {
      final baselinePath = _baselineStore.zipPath;
      final baselineFile = baselinePath == null ? null : File(baselinePath);
      final baselineExists = baselineFile != null && await baselineFile.exists();
      if (!baselineExists) {
        if (startEpoch == _baselineEpoch) {
          hasSyncBaseline = false;
          lastBaselineAt = null;
          uncommittedChangeCount = 0;
        }
        return DiffSummary(
          mode: DiffCompareMode.uncommitted,
          beforeLabel: tr('上次同步基线', 'Last Sync Baseline'),
          afterLabel: tr('当前本地配置', 'Current Local Config'),
          computedAt: DateTime.now(),
          hasBaseline: false,
          baselineNote: tr(
            '尚未建立同步基线（首次上传、应用配置或点击「建立基线」后自动生成）。',
            'No sync baseline yet. It is created automatically on upload/apply or when you click Capture Baseline.',
          ),
        );
      }

      final zipResult = await _readZipSnapshotWithMeta(baselinePath!);
      DateTime? capturedAt;
      if (zipResult.exportedAtIso != null) {
        capturedAt = DateTime.tryParse(zipResult.exportedAtIso!);
      }
      capturedAt ??= (await baselineFile.lastModified()).toUtc();
      final before = zipResult.snapshot;
      final servers = await _loadServers();
      final maskServerEnvSecrets = await _baselineCatalogUsesMaskedEnv(before);
      final after = await _collectLiveSnapshot(
        servers,
        maskServerEnvSecrets: maskServerEnvSecrets,
      );
      final items = _diffMaps(before, after, canRestoreFromBefore: true);

      if (startEpoch == _baselineEpoch) {
        hasSyncBaseline = true;
        lastBaselineAt = capturedAt;
        uncommittedChangeCount = items.length;
      }

      final timeHint = ' (${formatPackageTime(capturedAt)})';
      return DiffSummary(
        mode: DiffCompareMode.uncommitted,
        beforeLabel: '${tr('上次同步基线', 'Sync Baseline')}$timeHint',
        afterLabel: tr('当前本地配置', 'Current Local Config'),
        computedAt: DateTime.now(),
        hasBaseline: true,
        items: items,
      );
    } finally {
      if (!silent) _setLoading(false);
    }
  }

  Future<DiffSummary> computePendingApplyDiff() async {
    _setLoading(true);
    try {
      final before = <String, SnapshotFileEntry>{};
      final after = <String, SnapshotFileEntry>{};
      var anyCacheFound = false;

      for (final resource in AgentResourceKind.values) {
        for (final target in resource.webDavTargets) {
          final cacheDir = _cacheResourcePathProvider(resource, target);
          if (cacheDir != null && await _dirHasAnyRealFile(cacheDir)) {
            anyCacheFound = true;
            break;
          }
        }
        if (anyCacheFound) break;
      }

      final agyCacheRoot = _antigravityPluginsCachePathProvider();
      List<AntigravityPluginInfo> cachedAgyPlugins = const [];
      String? cachedAgyConfigDir;
      var hasCachedAgyConfig = false;
      if (agyCacheRoot != null && await Directory(agyCacheRoot).exists()) {
        cachedAgyPlugins = await AntigravityPluginInfo.scanDirectory(
          agyCacheRoot,
        );
        cachedAgyConfigDir = p.join(
          agyCacheRoot,
          AntigravityConfigSync.bundleDirName,
        );
        hasCachedAgyConfig = await Directory(cachedAgyConfigDir).exists();
        if (cachedAgyPlugins.isNotEmpty || hasCachedAgyConfig) {
          anyCacheFound = true;
        }
      }

      if (!anyCacheFound) {
        return DiffSummary(
          mode: DiffCompareMode.pendingApply,
          beforeLabel: tr('当前正式目录', 'Live Directories'),
          afterLabel: tr('本地 Hub 缓存', 'Local Hub Cache'),
          computedAt: DateTime.now(),
          hasBaseline: false,
          baselineNote: tr(
            '本地缓存目录为空，请先从 WebDAV 下载或合并配置后再预览待应用改动。',
            'Local Hub cache is empty. Download or merge from WebDAV first to preview pending apply.',
          ),
        );
      }

      // Mirror applyAllResourcesFromCache() semantics with Antigravity as primary source:
      // - Skill directory is skipped if cache is empty (prevents wiping live skills).
      // - Rule on Antigravity uses GEMINI.md, or synthesizes from legacy rules in cache.
      for (final resource in AgentResourceKind.values) {
        if (resource == AgentResourceKind.hook) continue;
        for (final target in resource.webDavTargets) {
          final cacheDir = _cacheResourcePathProvider(resource, target);
          final livePath = _liveResourcePathProvider(resource, target);
          final zipPrefix = ConfigBackupPaths.resourceZipDir(resource, target);
          final section = _sectionForResource(resource);

          if (resource == AgentResourceKind.rule &&
              target == SkillTarget.antigravity) {
            if (cacheDir == null) continue;
            final cachedGemini = File(p.join(cacheDir, 'GEMINI.md'));
            final ruleKey = '$zipPrefix/GEMINI.md';
            if (await cachedGemini.exists()) {
              await _addFileEntry(
                file: cachedGemini,
                key: ruleKey,
                displayPath: 'GEMINI.md',
                section: section,
                targetMap: after,
                attachLocalPath: false,
              );
            } else {
              final legacyRules = await CursorRuleMarkdown.loadGlobalRules(
                cacheDir,
              );
              if (legacyRules.isEmpty) continue;
              final buf = StringBuffer();
              for (final r in legacyRules) {
                buf
                  ..writeln('# ${r.heading}')
                  ..writeln()
                  ..writeln(r.body)
                  ..writeln();
              }
              final synthesizedBytes = Uint8List.fromList(
                utf8.encode('${buf.toString().trimRight()}\n'),
              );
              after[ruleKey] = SnapshotFileEntry(
                key: ruleKey,
                section: section,
                displayPath: 'GEMINI.md',
                sizeBytes: synthesizedBytes.length,
                sha256Hex: sha256.convert(synthesizedBytes).toString(),
                loadBytes: () async => synthesizedBytes,
              );
            }
            if (livePath != null && await File(livePath).exists()) {
              await _addFileEntry(
                file: File(livePath),
                key: ruleKey,
                displayPath: 'GEMINI.md',
                section: section,
                targetMap: before,
                attachLocalPath: true,
              );
            }
            continue;
          }

          final cachedMap = <String, SnapshotFileEntry>{};
          if (cacheDir != null && await Directory(cacheDir).exists()) {
            await _collectDirectoryFiles(
              dirPath: cacheDir,
              keyPrefix: zipPrefix,
              displayPrefix: '',
              section: section,
              targetMap: cachedMap,
              skipDotSegments: true,
              attachLocalPath: false,
            );
          }
          if (cachedMap.isEmpty) continue;
          after.addAll(cachedMap);
          if (livePath != null && await Directory(livePath).exists()) {
            await _collectDirectoryFiles(
              dirPath: livePath,
              keyPrefix: zipPrefix,
              displayPrefix: '',
              section: section,
              targetMap: before,
              skipDotSegments: true,
              attachLocalPath: true,
            );
          }
        }
      }

      // Antigravity Hook (`hooks.json` + `hooks/`): skipped when cache is empty
      // to match SkillSyncService._doApplyOne safety guard.
      final hookTarget = AgentResourceKind.hook.webDavTargets.firstOrNull;
      final hookCacheDir = hookTarget == null
          ? null
          : _cacheResourcePathProvider(AgentResourceKind.hook, hookTarget);
      final hookZipPrefix = ConfigBackupPaths.resourceZipDir(
        AgentResourceKind.hook,
        hookTarget ?? SkillTarget.antigravity,
      );
      final cachedHookMap = <String, SnapshotFileEntry>{};
      if (hookCacheDir != null && await Directory(hookCacheDir).exists()) {
        final cachedJson = File(
          p.join(hookCacheDir, CursorHooksBundle.jsonFileName),
        );
        if (await cachedJson.exists()) {
          await _addFileEntry(
            file: cachedJson,
            key: '$hookZipPrefix/${CursorHooksBundle.jsonFileName}',
            displayPath: CursorHooksBundle.jsonFileName,
            section: DiffSection.hook,
            targetMap: cachedHookMap,
            attachLocalPath: false,
          );
        }
        final cachedScriptsDir = p.join(
          hookCacheDir,
          CursorHooksBundle.scriptsDirName,
        );
        if (await Directory(cachedScriptsDir).exists()) {
          await _collectDirectoryFiles(
            dirPath: cachedScriptsDir,
            keyPrefix: '$hookZipPrefix/${CursorHooksBundle.scriptsDirName}',
            displayPrefix: '${CursorHooksBundle.scriptsDirName}/',
            section: DiffSection.hook,
            targetMap: cachedHookMap,
            skipDotSegments: true,
            attachLocalPath: false,
          );
        }
      }

      if (cachedHookMap.isNotEmpty && hookTarget != null) {
        after.addAll(cachedHookMap);
        final hooksLayout = _cursorHooksLayoutProvider();
        if (hooksLayout != null) {
          final liveJson = File(hooksLayout.hooksJsonPath);
          if (await liveJson.exists()) {
            await _addFileEntry(
              file: liveJson,
              key: '$hookZipPrefix/${CursorHooksBundle.jsonFileName}',
              displayPath: CursorHooksBundle.jsonFileName,
              section: DiffSection.hook,
              targetMap: before,
              attachLocalPath: true,
            );
          }
          if (await Directory(hooksLayout.hooksDirectoryPath).exists()) {
            await _collectDirectoryFiles(
              dirPath: hooksLayout.hooksDirectoryPath,
              keyPrefix: '$hookZipPrefix/${CursorHooksBundle.scriptsDirName}',
              displayPrefix: '${CursorHooksBundle.scriptsDirName}/',
              section: DiffSection.hook,
              targetMap: before,
              skipDotSegments: true,
              attachLocalPath: true,
            );
          }
        }
      }

      // Antigravity plugins & `.antigravity-config`: full-mirror semantics
      // whenever plugin or config cache is non-empty (matches applyFromCache).
      final agyLiveRoot = _antigravityPluginsPathProvider();
      final agyLayout = _antigravityConfigLayoutProvider();
      if (cachedAgyPlugins.isNotEmpty || hasCachedAgyConfig) {
        final cachedDirNames = {
          for (final plugin in cachedAgyPlugins) plugin.dirName,
        };
        for (final plugin in cachedAgyPlugins) {
          final keyPrefix =
              '${ConfigBackupPaths.antigravityPluginsZipDir}/${plugin.dirName}';
          final livePluginDir = agyLiveRoot == null
              ? null
              : p.join(agyLiveRoot, plugin.dirName);
          if (livePluginDir != null && await Directory(livePluginDir).exists()) {
            final plan = await AntigravityDiffSync.computeDirectoryDiff(
              sourceDir: plugin.path,
              targetDir: livePluginDir,
              isExcluded: (relParts, {required isDirectory}) =>
                  relParts.isNotEmpty &&
                  AntigravityPluginPackFilter.shouldSkipRelativePath(
                    p.posix.joinAll(relParts),
                  ),
              useSyncIgnore: true,
            );
            if (plan.toWrite.isNotEmpty) {
              await _addFileEntriesBatch(
                items: [
                  for (final rel in plan.toWrite)
                    (
                      path: p.joinAll([plugin.path, ...rel.split('/')]),
                      key: '$keyPrefix/$rel',
                      displayPath: '${plugin.dirName}/$rel',
                    ),
                ],
                section: DiffSection.antigravityPlugins,
                targetMap: after,
                attachLocalPath: false,
              );
            }
            final modifiedOrDeleted = [...plan.toWrite, ...plan.toDelete];
            final existingBeforeItems =
                <({String path, String key, String displayPath})>[];
            for (final rel in modifiedOrDeleted) {
              final diskPath = p.joinAll([livePluginDir, ...rel.split('/')]);
              if (await File(diskPath).exists()) {
                existingBeforeItems.add((
                  path: diskPath,
                  key: '$keyPrefix/$rel',
                  displayPath: '${plugin.dirName}/$rel',
                ));
              }
            }
            if (existingBeforeItems.isNotEmpty) {
              await _addFileEntriesBatch(
                items: existingBeforeItems,
                section: DiffSection.antigravityPlugins,
                targetMap: before,
                attachLocalPath: true,
              );
            }
          } else {
            await _collectAntigravityPluginFiles(
              pluginDirPath: plugin.path,
              keyPrefix: keyPrefix,
              displayPrefix: '${plugin.dirName}/',
              targetMap: after,
              attachLocalPath: false,
            );
          }
        }
        if (agyLiveRoot != null && await Directory(agyLiveRoot).exists()) {
          await for (final entity in Directory(
            agyLiveRoot,
          ).list(followLinks: false)) {
            if (entity is! Directory) continue;
            final dirName = p.basename(entity.path);
            if (dirName.startsWith('.') || cachedDirNames.contains(dirName)) {
              continue;
            }
            await _collectAntigravityPluginFiles(
              pluginDirPath: entity.path,
              keyPrefix:
                  '${ConfigBackupPaths.antigravityPluginsZipDir}/$dirName',
              displayPrefix: '$dirName/',
              targetMap: before,
              attachLocalPath: true,
            );
          }
        }
      }

      if (hasCachedAgyConfig && cachedAgyConfigDir != null) {
        await _collectAntigravityConfigCacheBundle(
          cachedConfigDir: cachedAgyConfigDir,
          liveLayout: agyLayout,
          beforeMap: before,
          afterMap: after,
        );
      }

      final items = _diffMaps(before, after, canRestoreFromBefore: false);
      return DiffSummary(
        mode: DiffCompareMode.pendingApply,
        beforeLabel: tr('当前正式目录', 'Live Directories'),
        afterLabel: tr('本地 Hub 缓存（即将应用）', 'Local Cache (Pending Apply)'),
        computedAt: DateTime.now(),
        hasBaseline: true,
        items: items,
      );
    } finally {
      _setLoading(false);
    }
  }

  Future<List<BackupArchiveOption>> listBackupArchives() async {
    final dirPath = _backupDirectoryProvider();
    if (dirPath == null || dirPath.trim().isEmpty) return const [];
    final dir = Directory(dirPath);
    if (!await dir.exists()) return const [];

    final options = <BackupArchiveOption>[];
    await for (final entity in dir.list(followLinks: false)) {
      if (entity is! File) continue;
      final name = p.basename(entity.path);
      if (p.extension(name).toLowerCase() != '.zip') continue;
      try {
        final stat = await entity.stat();
        options.add(
          BackupArchiveOption(
            path: entity.path,
            fileName: name,
            modifiedAt: stat.modified,
            sizeBytes: stat.size,
            isAuto: name.startsWith(AutoConfigBackupService.autoFilePrefix),
          ),
        );
      } catch (_) {}
    }
    options.sort((a, b) => b.modifiedAt.compareTo(a.modifiedAt));
    return options;
  }

  Future<DiffSummary> computeBackupDiff({
    required String beforeZipPath,
    String? afterZipPath,
  }) async {
    _setLoading(true);
    try {
      final beforeFile = File(beforeZipPath);
      if (!await beforeFile.exists()) {
        return DiffSummary(
          mode: DiffCompareMode.backupHistory,
          beforeLabel: p.basename(beforeZipPath),
          afterLabel: afterZipPath == null
              ? tr('当前本地配置', 'Current Local Config')
              : p.basename(afterZipPath),
          computedAt: DateTime.now(),
          hasBaseline: false,
          baselineNote: tr(
            '未找到指定的备份文件：$beforeZipPath',
            'Backup archive not found: $beforeZipPath',
          ),
        );
      }

      final before = await _readZipSnapshot(beforeZipPath);
      final Map<String, SnapshotFileEntry> after;
      final String afterLabel;
      final bool canRestore;

      if (afterZipPath == null) {
        final servers = await _loadServers();
        after = await _collectLiveSnapshot(servers);
        afterLabel = tr('当前本地配置', 'Current Local Config');
        canRestore = true;
      } else {
        final afterFile = File(afterZipPath);
        if (!await afterFile.exists()) {
          return DiffSummary(
            mode: DiffCompareMode.backupHistory,
            beforeLabel: p.basename(beforeZipPath),
            afterLabel: p.basename(afterZipPath),
            computedAt: DateTime.now(),
            hasBaseline: false,
            baselineNote: tr(
              '未找到目标备份文件：$afterZipPath',
              'Target backup archive not found: $afterZipPath',
            ),
          );
        }
        after = await _readZipSnapshot(afterZipPath);
        afterLabel = p.basename(afterZipPath);
        canRestore = false;
      }

      final items = _diffMaps(
        before,
        after,
        canRestoreFromBefore: canRestore,
      );
      return DiffSummary(
        mode: DiffCompareMode.backupHistory,
        beforeLabel: p.basename(beforeZipPath),
        afterLabel: afterLabel,
        computedAt: DateTime.now(),
        hasBaseline: true,
        items: items,
      );
    } finally {
      _setLoading(false);
    }
  }

  Future<TextDiffResult?> loadTextDiff(
    FileDiffItem item, {
    required bool maskSecrets,
    int contextLines = 3,
  }) async {
    if (!item.isTextDiffable) return null;
    final beforeBytes = item.before == null
        ? Uint8List(0)
        : (await item.before!.loadBytes() ?? Uint8List(0));
    final afterBytes = item.after == null
        ? Uint8List(0)
        : (await item.after!.loadBytes() ?? Uint8List(0));

    Map<String, String> unmaskEnvHashes = const {};
    if (!maskSecrets && item.key == ConfigBackupPaths.catalogFile) {
      final servers = await _loadServers();
      unmaskEnvHashes = {
        for (final server in servers)
          for (final entry in server.env.entries)
            ConfigBackupService.maskEnvValueDeterministic(
              entry.key,
              entry.value,
            ): entry.value,
      };
    }

    final itemKey = item.key;
    return Isolate.run(
      () => _computeTextDiffIsolate(
        itemKey: itemKey,
        beforeBytes: beforeBytes,
        afterBytes: afterBytes,
        maskSecrets: maskSecrets,
        contextLines: contextLines,
        unmaskEnvHashes: unmaskEnvHashes,
      ),
    );
  }

  Future<({bool ok, String message})> restoreFileFromBefore(
    FileDiffItem item,
  ) async {
    if (!item.canRestoreFromBefore || item.section == DiffSection.catalog) {
      return (
        ok: false,
        message: tr(
          '该项目不支持单文件还原（MCP 清单请使用配置备份恢复）',
          'Single-file restore is not available for this item (use Config Backup for Catalog)',
        ),
      );
    }

    final resolved = _resolveLiveTargetWithRoot(item.key);
    if (resolved == null) {
      return (
        ok: false,
        message: tr(
          '无法解析目标路径：${item.displayPath}',
          'Could not resolve local target path for ${item.displayPath}',
        ),
      );
    }

    try {
      await ResilientFileOps.assertNoSymlinkBetween(
        rootDir: resolved.rootDir,
        targetPath: resolved.targetPath,
      );
      final targetFile = File(resolved.targetPath);
      final configJsonKey =
          '${ConfigBackupPaths.antigravityPluginsZipDir}/${AntigravityConfigSync.bundleDirName}/${AntigravityConfigSync.configJsonRelative}';
      if (item.before == null) {
        if (item.key == configJsonKey && await targetFile.exists()) {
          final existingRaw = await targetFile.readAsString();
          final keptRaw = AntigravityConfigSync.applyConfigJsonToTarget(
            sourceRaw: '{}',
            existingTargetRaw: existingRaw,
          );
          final keptDecoded = jsonDecode(keptRaw);
          if (keptDecoded is Map && keptDecoded.isEmpty) {
            await ResilientFileOps.deleteEntityResilient(targetFile);
          } else {
            await ResilientFileOps.writeStringAtomic(targetFile, keptRaw);
            scheduleUncommittedBadgeRefresh();
            return (
              ok: true,
              message: tr(
                '已还原并保留本机专属配置字段：${item.displayPath}',
                'Restored while preserving machine-local fields: ${item.displayPath}',
              ),
            );
          }
        } else if (await targetFile.exists()) {
          await ResilientFileOps.deleteEntityResilient(targetFile);
        }
        scheduleUncommittedBadgeRefresh();
        return (
          ok: true,
          message: tr(
            '已删除新增文件：${item.displayPath}',
            'Removed added file: ${item.displayPath}',
          ),
        );
      }

      final bytes = await item.before!.loadBytes();
      if (bytes == null) {
        return (
          ok: false,
          message: tr(
            '无法读取基准文件内容：${item.displayPath}',
            'Could not read baseline bytes for ${item.displayPath}',
          ),
        );
      }

      if (item.key == configJsonKey) {
        final incomingRaw = utf8.decode(bytes, allowMalformed: true);
        final existingRaw = await targetFile.exists()
            ? await targetFile.readAsString()
            : null;
        final mergedRaw = AntigravityConfigSync.applyConfigJsonToTarget(
          sourceRaw: incomingRaw,
          existingTargetRaw: existingRaw,
        );
        await ResilientFileOps.writeStringAtomic(targetFile, mergedRaw);
      } else {
        await ResilientFileOps.writeBytesAtomic(targetFile, bytes);
      }

      scheduleUncommittedBadgeRefresh();
      return (
        ok: true,
        message: tr(
          '已还原文件：${item.displayPath}',
          'Restored file: ${item.displayPath}',
        ),
      );
    } catch (error) {
      return (
        ok: false,
        message: tr('还原失败：$error', 'Restore failed: $error'),
      );
    }
  }

  static final RegExp _sha256EnvPattern = RegExp(r'^sha256:[0-9a-f]{64}$');

  Future<bool> _baselineCatalogUsesMaskedEnv(
    Map<String, SnapshotFileEntry> before,
  ) async {
    final catalogEntry = before[ConfigBackupPaths.catalogFile];
    if (catalogEntry == null) return true;
    try {
      final bytes = await catalogEntry.loadBytes();
      if (bytes == null) return true;
      final decoded = jsonDecode(utf8.decode(bytes, allowMalformed: true));
      if (decoded is! Map<String, dynamic>) return true;
      final rawServers = decoded['servers'];
      if (rawServers is! List) return true;
      for (final item in rawServers) {
        if (item is! Map) continue;
        final env = item['env'];
        if (env is! Map || env.isEmpty) continue;
        for (final value in env.values) {
          if (value is String && !_sha256EnvPattern.hasMatch(value)) {
            return false;
          }
        }
      }
      return true;
    } catch (_) {
      return true;
    }
  }

  Future<Map<String, SnapshotFileEntry>> _collectLiveSnapshot(
    List<McpServerEntry> servers, {
    bool maskServerEnvSecrets = false,
  }) async {
    final map = <String, SnapshotFileEntry>{};

    // 1) MCP Catalog (matches ConfigBackupService.exportToZip format)
    final catalogBytes = ConfigBackupService.serializeCatalogJsonBytes(
      servers,
      maskServerEnvSecrets: maskServerEnvSecrets,
    );
    map[ConfigBackupPaths.catalogFile] = SnapshotFileEntry(
      key: ConfigBackupPaths.catalogFile,
      section: DiffSection.catalog,
      displayPath: ConfigBackupPaths.catalogFile,
      sizeBytes: catalogBytes.length,
      sha256Hex: sha256.convert(catalogBytes).toString(),
      loadBytes: () async => catalogBytes,
      localAbsolutePath: McpPaths.catalogPath,
    );

    final resourceSpecs =
        <({String livePath, String zipPrefix, DiffSection section})>[];
    for (final resource in AgentResourceKind.values) {
      if (resource == AgentResourceKind.hook) continue;
      for (final target in resource.webDavTargets) {
        final livePath = _liveResourcePathProvider(resource, target);
        if (livePath == null) continue;
        resourceSpecs.add((
          livePath: livePath,
          zipPrefix: ConfigBackupPaths.resourceZipDir(resource, target),
          section: _sectionForResource(resource),
        ));
      }
    }

    final hooksLayout = _cursorHooksLayoutProvider();
    final hookTarget = AgentResourceKind.hook.webDavTargets.firstOrNull;
    final hookZipPrefix = hookTarget == null
        ? null
        : ConfigBackupPaths.resourceZipDir(AgentResourceKind.hook, hookTarget);
    final codexAgentsMd = _codexAgentsMdPathProvider();
    final pluginsRoot = _antigravityPluginsPathProvider();
    final configLayout = _antigravityConfigLayoutProvider();
    final knownStats = _snapshotStore.snapshotKnownFileStats();

    final collected = await Isolate.run(
      () => _collectLiveSnapshotIsolate((
        resourceSpecs: resourceSpecs,
        hooksJsonPath: hooksLayout?.hooksJsonPath,
        hooksDirectoryPath: hooksLayout?.hooksDirectoryPath,
        hookZipPrefix: hookZipPrefix,
        codexAgentsMdPath: codexAgentsMd,
        pluginsRoot: pluginsRoot,
        configLayout: configLayout == null
            ? null
            : (
                homeDir: configLayout.homeDir,
                configJsonPath: configLayout.configJsonPath,
                sidecarsDir: configLayout.sidecarsDir,
                pluginDataDir: configLayout.pluginDataDir,
              ),
        knownStats: knownStats,
      )),
    );

    for (final item in collected.diskItems) {
      final path = item.filePath;
      final hashMeta =
          collected.updatedHashes[path] ??
          _snapshotStore.getCachedFileHash(path);
      if (hashMeta == null) continue;
      map[item.key] = SnapshotFileEntry(
        key: item.key,
        section: item.section,
        displayPath: item.displayPath,
        sizeBytes: hashMeta.size,
        sha256Hex: hashMeta.sha256,
        loadBytes: () async {
          final f = File(path);
          if (!await f.exists()) return null;
          return f.readAsBytes();
        },
        localAbsolutePath: path,
      );
    }

    _snapshotStore.applyFileHashUpdates(
      updated: collected.updatedHashes,
      hits: collected.cacheHitPaths,
      missing: collected.missingPaths,
    );

    for (final item in collected.memoryItems) {
      final bytes = item.bytes;
      map[item.key] = SnapshotFileEntry(
        key: item.key,
        section: item.section,
        displayPath: item.displayPath,
        sizeBytes: bytes.length,
        sha256Hex: item.sha256Hex,
        loadBytes: () async => bytes,
        localAbsolutePath: item.localAbsolutePath,
      );
    }

    return map;
  }

  Future<void> _collectAntigravityConfigCacheBundle({
    required String cachedConfigDir,
    required AntigravityConfigLayout? liveLayout,
    required Map<String, SnapshotFileEntry> beforeMap,
    required Map<String, SnapshotFileEntry> afterMap,
  }) async {
    final configKeyPrefix =
        '${ConfigBackupPaths.antigravityPluginsZipDir}/${AntigravityConfigSync.bundleDirName}';

    // Compare config.json using AntigravityConfigSync.inspectLocalDiff so
    // formatting-only differences (compact JSON, indentation, CRLF) never trigger false Modified.
    final cachedConfigFile = File(
      p.join(cachedConfigDir, AntigravityConfigSync.configJsonRelative),
    );
    if (await cachedConfigFile.exists()) {
      final configKey =
          '$configKeyPrefix/${AntigravityConfigSync.configJsonRelative}';
      final display =
          '${AntigravityConfigSync.bundleDirName}/${AntigravityConfigSync.configJsonRelative}';
      if (liveLayout != null) {
        final cfgSummary = await AntigravityConfigSync.inspectLocalDiff(
          sourceConfigBundleDir: cachedConfigDir,
          layout: liveLayout,
        );
        if (cfgSummary.configJsonChanged && cfgSummary.nextConfigJson != null) {
          final liveFile = File(liveLayout.configJsonPath);
          if (await liveFile.exists()) {
            final existingRaw = await liveFile.readAsString();
            final prettyBefore = _tryPrettyJson(existingRaw);
            final liveBytes = Uint8List.fromList(utf8.encode(prettyBefore));
            beforeMap[configKey] = SnapshotFileEntry(
              key: configKey,
              section: DiffSection.antigravityPlugins,
              displayPath: display,
              sizeBytes: liveBytes.length,
              sha256Hex: sha256.convert(liveBytes).toString(),
              loadBytes: () async => liveBytes,
              localAbsolutePath: liveLayout.configJsonPath,
            );
          }
          final appliedBytes = Uint8List.fromList(
            utf8.encode(cfgSummary.nextConfigJson!),
          );
          afterMap[configKey] = SnapshotFileEntry(
            key: configKey,
            section: DiffSection.antigravityPlugins,
            displayPath: display,
            sizeBytes: appliedBytes.length,
            sha256Hex: sha256.convert(appliedBytes).toString(),
            loadBytes: () async => appliedBytes,
          );
        }
      } else {
        try {
          final cachedRaw = await cachedConfigFile.readAsString();
          final appliedRaw = AntigravityConfigSync.applyConfigJsonToTarget(
            sourceRaw: cachedRaw,
          );
          final appliedBytes = Uint8List.fromList(utf8.encode(appliedRaw));
          afterMap[configKey] = SnapshotFileEntry(
            key: configKey,
            section: DiffSection.antigravityPlugins,
            displayPath: display,
            sizeBytes: appliedBytes.length,
            sha256Hex: sha256.convert(appliedBytes).toString(),
            loadBytes: () async => appliedBytes,
          );
        } on FormatException catch (error) {
          debugPrint('跳过语法无效的缓存 Antigravity config.json：$error');
        }
      }
    }

    // Compare sidecars & plugin_data independently so missing cache subdirs
    // also preview deletions of non-excluded live files.
    final cachedSidecars = p.join(
      cachedConfigDir,
      AntigravityConfigSync.sidecarsRelative,
    );
    if (await Directory(cachedSidecars).exists()) {
      await _collectFilteredFiles(
        dirPath: cachedSidecars,
        keyPrefix: '$configKeyPrefix/${AntigravityConfigSync.sidecarsRelative}',
        displayPrefix:
            '${AntigravityConfigSync.bundleDirName}/${AntigravityConfigSync.sidecarsRelative}/',
        section: DiffSection.antigravityPlugins,
        targetMap: afterMap,
        isExcluded: AntigravityConfigSync.isSidecarExcluded,
        attachLocalPath: false,
      );
    }
    if (liveLayout != null && await Directory(liveLayout.sidecarsDir).exists()) {
      await _collectFilteredFiles(
        dirPath: liveLayout.sidecarsDir,
        keyPrefix: '$configKeyPrefix/${AntigravityConfigSync.sidecarsRelative}',
        displayPrefix:
            '${AntigravityConfigSync.bundleDirName}/${AntigravityConfigSync.sidecarsRelative}/',
        section: DiffSection.antigravityPlugins,
        targetMap: beforeMap,
        isExcluded: AntigravityConfigSync.isSidecarExcluded,
        attachLocalPath: true,
      );
    }

    final cachedPluginData = p.join(
      cachedConfigDir,
      AntigravityConfigSync.pluginDataRelative,
    );
    if (await Directory(cachedPluginData).exists()) {
      await _collectFilteredFiles(
        dirPath: cachedPluginData,
        keyPrefix:
            '$configKeyPrefix/${AntigravityConfigSync.pluginDataRelative}',
        displayPrefix:
            '${AntigravityConfigSync.bundleDirName}/${AntigravityConfigSync.pluginDataRelative}/',
        section: DiffSection.antigravityPlugins,
        targetMap: afterMap,
        isExcluded: AntigravityConfigSync.isPluginDataExcluded,
        attachLocalPath: false,
      );
    }
    if (liveLayout != null &&
        await Directory(liveLayout.pluginDataDir).exists()) {
      await _collectFilteredFiles(
        dirPath: liveLayout.pluginDataDir,
        keyPrefix:
            '$configKeyPrefix/${AntigravityConfigSync.pluginDataRelative}',
        displayPrefix:
            '${AntigravityConfigSync.bundleDirName}/${AntigravityConfigSync.pluginDataRelative}/',
        section: DiffSection.antigravityPlugins,
        targetMap: beforeMap,
        isExcluded: AntigravityConfigSync.isPluginDataExcluded,
        attachLocalPath: true,
      );
    }
  }

  Future<Map<String, SnapshotFileEntry>> _readZipSnapshot(
    String zipPath,
  ) async => (await _readZipSnapshotWithMeta(zipPath)).snapshot;

  Future<({String? exportedAtIso, Map<String, SnapshotFileEntry> snapshot})>
  _readZipSnapshotWithMeta(String zipPath) async {
    final loadedMeta = await _snapshotStore.readZipSnapshotMeta(zipPath);
    final raw = loadedMeta.raw;
    final map = <String, SnapshotFileEntry>{};
    for (final entry in raw.entries) {
      final mapped = _classifyKey(entry.normalizedKey);
      if (mapped == null) continue;
      final rawEntryName = entry.rawEntryName;
      map[entry.normalizedKey] = SnapshotFileEntry(
        key: entry.normalizedKey,
        section: mapped.section,
        displayPath: mapped.displayPath,
        sizeBytes: entry.sizeBytes,
        sha256Hex: entry.sha256Hex,
        loadBytes: () => _snapshotStore.readZipEntryBytes(
          zipPath: zipPath,
          rawEntryName: rawEntryName,
          cacheGen: loadedMeta.cacheGen,
          fileSize: loadedMeta.fileSize,
          fileMtimeMs: loadedMeta.fileMtimeMs,
        ),
        localAbsolutePath: _resolveLiveTargetPath(entry.normalizedKey),
      );
    }
    return (exportedAtIso: raw.exportedAtIso, snapshot: map);
  }

  Future<void> _collectDirectoryFiles({
    required String dirPath,
    required String keyPrefix,
    required String displayPrefix,
    required DiffSection section,
    required Map<String, SnapshotFileEntry> targetMap,
    required bool skipDotSegments,
    required bool attachLocalPath,
    bool useSyncPackFilter = true,
  }) async {
    final entries = await PrunedDirWalker.collectFiles(
      rootDir: dirPath,
      skipDotEntries: skipDotSegments,
      useSyncPackFilter: useSyncPackFilter,
      useSyncIgnore: useSyncPackFilter,
      sortByRelativePath: true,
    );
    await _addFileEntriesBatch(
      items: [
        for (final entry in entries)
          if (!ZipPackageMeta.isReservedEntry(entry.relativePosix))
            (
              path: entry.filePath,
              key: '$keyPrefix/${entry.relativePosix}',
              displayPath: '$displayPrefix${entry.relativePosix}',
            ),
      ],
      section: section,
      targetMap: targetMap,
      attachLocalPath: attachLocalPath,
    );
  }

  Future<void> _collectAntigravityPluginFiles({
    required String pluginDirPath,
    required String keyPrefix,
    required String displayPrefix,
    required Map<String, SnapshotFileEntry> targetMap,
    required bool attachLocalPath,
  }) async {
    final entries = await PrunedDirWalker.collectFiles(
      rootDir: pluginDirPath,
      skipDotEntries: false,
      useSyncPackFilter: true,
      useSyncIgnore: true,
      sortByRelativePath: true,
    );
    await _addFileEntriesBatch(
      items: [
        for (final entry in entries)
          if (!ZipPackageMeta.isReservedEntry(entry.relativePosix))
            (
              path: entry.filePath,
              key: '$keyPrefix/${entry.relativePosix}',
              displayPath: '$displayPrefix${entry.relativePosix}',
            ),
      ],
      section: DiffSection.antigravityPlugins,
      targetMap: targetMap,
      attachLocalPath: attachLocalPath,
    );
  }

  Future<void> _collectFilteredFiles({
    required String dirPath,
    required String keyPrefix,
    required String displayPrefix,
    required DiffSection section,
    required Map<String, SnapshotFileEntry> targetMap,
    required bool Function(List<String> segments, {required bool isDirectory})
    isExcluded,
    required bool attachLocalPath,
  }) async {
    final collected = await PrunedDirWalker.collectFiles(
      rootDir: dirPath,
      isExcluded: isExcluded,
    );
    if (collected.isEmpty) return;
    final items = [
      for (final entry in collected)
        (
          path: entry.filePath,
          key: '$keyPrefix/${entry.relativePosix}',
          displayPath: '$displayPrefix${entry.relativePosix}',
        ),
    ];
    await _addFileEntriesBatch(
      items: items,
      section: section,
      targetMap: targetMap,
      attachLocalPath: attachLocalPath,
    );
  }

  Future<void> _addFileEntriesBatch({
    required List<({String path, String key, String displayPath})> items,
    required DiffSection section,
    required Map<String, SnapshotFileEntry> targetMap,
    required bool attachLocalPath,
  }) async {
    if (items.isEmpty) return;
    final resolved = await _snapshotStore.resolveLocalFileHashes([
      for (final item in items) item.path,
    ]);
    for (final item in items) {
      final meta = resolved[item.path];
      if (meta == null) continue;
      final path = item.path;
      targetMap[item.key] = SnapshotFileEntry(
        key: item.key,
        section: section,
        displayPath: item.displayPath,
        sizeBytes: meta.size,
        sha256Hex: meta.sha256,
        loadBytes: () async {
          final f = File(path);
          if (!await f.exists()) return null;
          return f.readAsBytes();
        },
        localAbsolutePath:
            attachLocalPath ? path : _resolveLiveTargetPath(item.key),
      );
    }
  }

  Future<void> _addFileEntry({
    required File file,
    required String key,
    required String displayPath,
    required DiffSection section,
    required Map<String, SnapshotFileEntry> targetMap,
    required bool attachLocalPath,
  }) => _addFileEntriesBatch(
    items: [(path: file.path, key: key, displayPath: displayPath)],
    section: section,
    targetMap: targetMap,
    attachLocalPath: attachLocalPath,
  );

  List<FileDiffItem> _diffMaps(
    Map<String, SnapshotFileEntry> before,
    Map<String, SnapshotFileEntry> after, {
    required bool canRestoreFromBefore,
  }) {
    final allKeys = <String>{...before.keys, ...after.keys}.toList()..sort();
    final items = <FileDiffItem>[];

    for (final key in allKeys) {
      final oldEntry = before[key];
      final newEntry = after[key];
      if (oldEntry != null &&
          newEntry != null &&
          oldEntry.sha256Hex == newEntry.sha256Hex) {
        continue;
      }

      final status = oldEntry == null
          ? FileChangeStatus.added
          : (newEntry == null
                ? FileChangeStatus.deleted
                : FileChangeStatus.modified);

      final sample = newEntry ?? oldEntry!;
      final isBinary = _isBinaryExtension(key);
      final maxSize = oldEntry != null && newEntry != null
          ? (oldEntry.sizeBytes > newEntry.sizeBytes
                ? oldEntry.sizeBytes
                : newEntry.sizeBytes)
          : sample.sizeBytes;
      final isTooLarge = maxSize > maxTextDiffBytes;

      items.add(
        FileDiffItem(
          key: key,
          section: sample.section,
          displayPath: sample.displayPath,
          status: status,
          before: oldEntry,
          after: newEntry,
          isBinary: isBinary,
          isTooLarge: isTooLarge,
          canRestoreFromBefore:
              canRestoreFromBefore && sample.section != DiffSection.catalog,
        ),
      );
    }

    items.sort((a, b) {
      final secCmp = a.section.sortOrder.compareTo(b.section.sortOrder);
      if (secCmp != 0) return secCmp;
      return a.displayPath.compareTo(b.displayPath);
    });
    return items;
  }

  ({DiffSection section, String displayPath})? _classifyKey(String key) {
    if (key == ConfigBackupPaths.catalogFile) {
      return (section: DiffSection.catalog, displayPath: key);
    }
    if (key == ConfigBackupPaths.codexAgentsMdZipPath ||
        key ==
            '${ConfigBackupPaths.resourceZipDir(AgentResourceKind.rule, SkillTarget.codex)}/AGENTS.md') {
      return (section: DiffSection.codexAgents, displayPath: 'AGENTS.md');
    }

    final agyPrefix = '${ConfigBackupPaths.antigravityPluginsZipDir}/';
    if (key.startsWith(agyPrefix)) {
      return (
        section: DiffSection.antigravityPlugins,
        displayPath: key.substring(agyPrefix.length),
      );
    }

    for (final resource in AgentResourceKind.values) {
      for (final target in [SkillTarget.antigravity, SkillTarget.cursor]) {
        final prefix = '${ConfigBackupPaths.resourceZipDir(resource, target)}/';
        if (key.startsWith(prefix)) {
          return (
            section: _sectionForResource(resource),
            displayPath: key.substring(prefix.length),
          );
        }
      }
    }
    return null;
  }

  String? _resolveLiveTargetPath(String key) =>
      _resolveLiveTargetWithRoot(key)?.targetPath;

  ({String rootDir, String targetPath})? _resolveLiveTargetWithRoot(String key) {
    if (key == ConfigBackupPaths.catalogFile) {
      final path = McpPaths.catalogPath;
      if (path == null) return null;
      return (rootDir: p.dirname(path), targetPath: path);
    }
    if (key == ConfigBackupPaths.codexAgentsMdZipPath ||
        key ==
            '${ConfigBackupPaths.resourceZipDir(AgentResourceKind.rule, SkillTarget.codex)}/AGENTS.md') {
      final path = _codexAgentsMdPathProvider();
      if (path == null) return null;
      return (rootDir: p.dirname(path), targetPath: path);
    }

    final agyPrefix = '${ConfigBackupPaths.antigravityPluginsZipDir}/';
    if (key.startsWith(agyPrefix)) {
      final rel = key.substring(agyPrefix.length);
      final configBundlePrefix = '${AntigravityConfigSync.bundleDirName}/';
      if (rel.startsWith(configBundlePrefix)) {
        final layout = _antigravityConfigLayoutProvider();
        if (layout == null) return null;
        final target = _resolveAntigravityConfigDiskPath(key, layout);
        if (target == null) return null;
        return (rootDir: layout.homeDir, targetPath: target);
      }
      final pluginsRoot = _antigravityPluginsPathProvider();
      if (pluginsRoot == null) return null;
      final target = _safeJoin(pluginsRoot, rel);
      if (target == null) return null;
      return (rootDir: pluginsRoot, targetPath: target);
    }

    for (final hookTarget in [SkillTarget.antigravity, SkillTarget.cursor]) {
      final hookPrefix =
          '${ConfigBackupPaths.resourceZipDir(AgentResourceKind.hook, hookTarget)}/';
      if (key.startsWith(hookPrefix)) {
        final layout = hookTarget == SkillTarget.antigravity
            ? _cursorHooksLayoutProvider()
            : _legacyCursorHooksLayoutProvider();
        if (layout == null) return null;
        final rel = key.substring(hookPrefix.length);
        if (rel == CursorHooksBundle.jsonFileName) {
          return (
            rootDir: layout.configDirectory,
            targetPath: layout.hooksJsonPath,
          );
        }
        final scriptsPrefix = '${CursorHooksBundle.scriptsDirName}/';
        if (rel.startsWith(scriptsPrefix)) {
          final target = _safeJoin(
            layout.hooksDirectoryPath,
            rel.substring(scriptsPrefix.length),
          );
          if (target == null) return null;
          return (rootDir: layout.hooksDirectoryPath, targetPath: target);
        }
        return null;
      }
    }

    for (final resource in AgentResourceKind.values) {
      if (resource == AgentResourceKind.hook) continue;
      for (final target in [SkillTarget.antigravity, SkillTarget.cursor]) {
        final prefix = '${ConfigBackupPaths.resourceZipDir(resource, target)}/';
        if (key.startsWith(prefix)) {
          final rel = key.substring(prefix.length);
          final base = _liveResourcePathProvider(resource, target);
          if (base == null) return null;
          if (resource == AgentResourceKind.rule &&
              target == SkillTarget.antigravity) {
            // Antigravity rule path IS the single file `~/.gemini/GEMINI.md`.
            if (rel == p.basename(base) || rel == 'GEMINI.md') {
              return (rootDir: p.dirname(base), targetPath: base);
            }
            return null;
          }
          final joined = _safeJoin(base, rel);
          if (joined == null) return null;
          return (rootDir: base, targetPath: joined);
        }
      }
    }
    return null;
  }

  String? _resolveAntigravityConfigDiskPath(
    String zipPath,
    AntigravityConfigLayout layout,
  ) {
    final prefix =
        '${ConfigBackupPaths.antigravityPluginsZipDir}/${AntigravityConfigSync.bundleDirName}/';
    if (!zipPath.startsWith(prefix)) return null;
    final rel = zipPath.substring(prefix.length);
    if (rel == AntigravityConfigSync.configJsonRelative) {
      return layout.configJsonPath;
    }
    final sidecarsPrefix = '${AntigravityConfigSync.sidecarsRelative}/';
    if (rel.startsWith(sidecarsPrefix)) {
      return _safeJoin(layout.sidecarsDir, rel.substring(sidecarsPrefix.length));
    }
    final dataPrefix = '${AntigravityConfigSync.pluginDataRelative}/';
    if (rel.startsWith(dataPrefix)) {
      return _safeJoin(layout.pluginDataDir, rel.substring(dataPrefix.length));
    }
    return null;
  }

  String _tryPrettyJson(String raw) {
    try {
      final decoded = jsonDecode(raw);
      return const JsonEncoder.withIndent('  ').convert(decoded);
    } catch (_) {
      return raw;
    }
  }

  String? _safeJoin(String rootDir, String posixRel) {
    if (posixRel.contains('\\') || posixRel.contains(':')) return null;
    final segments = posixRel
        .split('/')
        .where((s) => s.isNotEmpty)
        .toList();
    if (segments.isEmpty) return null;
    if (segments.any(
      (s) => s == '..' || s == '.' || s.contains(':') || s.contains('\\'),
    )) {
      return null;
    }
    final rootNorm = p.normalize(p.absolute(rootDir));
    final joinedNorm = p.normalize(p.absolute(p.joinAll([rootDir, ...segments])));
    if (!p.isWithin(rootNorm, joinedNorm)) return null;
    return joinedNorm;
  }

  Future<bool> _dirHasAnyRealFile(String dirPath) =>
      PrunedDirWalker.hasAnyIncludedFile(
        dirPath: dirPath,
        skipDotEntries: true,
        useSyncPackFilter: true,
      );

  DiffSection _sectionForResource(AgentResourceKind resource) =>
      switch (resource) {
        AgentResourceKind.skill => DiffSection.skill,
        AgentResourceKind.command => DiffSection.command,
        AgentResourceKind.rule => DiffSection.rule,
        AgentResourceKind.hook => DiffSection.hook,
      };

  bool _isBinaryExtension(String key) {
    final ext = p.extension(key).toLowerCase();
    return _binaryExtensions.contains(ext);
  }

  void _setLoading(bool value) {
    loading = value;
    _safeNotify();
  }

  void _safeNotify() {
    if (!_disposed) {
      notifyListeners();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _badgeDebounceTimer?.cancel();
    _badgeDebounceTimer = null;
    super.dispose();
  }
}

typedef _LiveSnapshotIsolateInput = ({
  List<({String livePath, String zipPrefix, DiffSection section})>
  resourceSpecs,
  String? hooksJsonPath,
  String? hooksDirectoryPath,
  String? hookZipPrefix,
  String? codexAgentsMdPath,
  String? pluginsRoot,
  ({
    String homeDir,
    String configJsonPath,
    String sidecarsDir,
    String pluginDataDir,
  })?
  configLayout,
  Map<String, ({int size, int mtimeMs})> knownStats,
});

typedef _LiveSnapshotDiskItem = ({
  String key,
  DiffSection section,
  String displayPath,
  String filePath,
});

typedef _LiveSnapshotMemoryItem = ({
  String key,
  DiffSection section,
  String displayPath,
  Uint8List bytes,
  String sha256Hex,
  String localAbsolutePath,
});

typedef _LiveSnapshotIsolateOutput = ({
  List<_LiveSnapshotDiskItem> diskItems,
  List<_LiveSnapshotMemoryItem> memoryItems,
  Map<String, ({int size, int mtimeMs, String sha256})> updatedHashes,
  List<String> cacheHitPaths,
  List<String> missingPaths,
});

_LiveSnapshotIsolateOutput _collectLiveSnapshotIsolate(
  _LiveSnapshotIsolateInput input,
) {
  final diskItems = <_LiveSnapshotDiskItem>[];
  final memoryItems = <_LiveSnapshotMemoryItem>[];

  // Primary Skill / Rule / Command resources
  for (final spec in input.resourceSpecs) {
    final type = FileSystemEntity.typeSync(spec.livePath, followLinks: false);
    if (type == FileSystemEntityType.notFound) continue;
    if (type == FileSystemEntityType.file) {
      final base = p.basename(spec.livePath);
      diskItems.add((
        key: '${spec.zipPrefix}/$base',
        section: spec.section,
        displayPath: base,
        filePath: spec.livePath,
      ));
      continue;
    }
    if (type == FileSystemEntityType.directory) {
      final entries = PrunedDirWalker.collectFilesSync(
        rootDir: spec.livePath,
        skipDotEntries: true,
        useSyncPackFilter: true,
        useSyncIgnore: true,
        sortByRelativePath: true,
      );
      for (final entry in entries) {
        if (ZipPackageMeta.isReservedEntry(entry.relativePosix)) continue;
        diskItems.add((
          key: '${spec.zipPrefix}/${entry.relativePosix}',
          section: spec.section,
          displayPath: entry.relativePosix,
          filePath: entry.filePath,
        ));
      }
    }
  }

  // Primary Hooks (`hooks.json` + `hooks/`)
  final hookPrefix = input.hookZipPrefix;
  if (hookPrefix != null) {
    final jsonPath = input.hooksJsonPath;
    if (jsonPath != null &&
        FileSystemEntity.typeSync(jsonPath, followLinks: false) ==
            FileSystemEntityType.file) {
      diskItems.add((
        key: '$hookPrefix/${CursorHooksBundle.jsonFileName}',
        section: DiffSection.hook,
        displayPath: CursorHooksBundle.jsonFileName,
        filePath: jsonPath,
      ));
    }
    final hooksDir = input.hooksDirectoryPath;
    if (hooksDir != null &&
        FileSystemEntity.typeSync(hooksDir, followLinks: false) ==
            FileSystemEntityType.directory) {
      final entries = PrunedDirWalker.collectFilesSync(
        rootDir: hooksDir,
        skipDotEntries: true,
        useSyncPackFilter: true,
        useSyncIgnore: true,
        sortByRelativePath: true,
      );
      for (final entry in entries) {
        if (ZipPackageMeta.isReservedEntry(entry.relativePosix)) continue;
        diskItems.add((
          key:
              '$hookPrefix/${CursorHooksBundle.scriptsDirName}/${entry.relativePosix}',
          section: DiffSection.hook,
          displayPath:
              '${CursorHooksBundle.scriptsDirName}/${entry.relativePosix}',
          filePath: entry.filePath,
        ));
      }
    }
  }

  // Codex AGENTS.md
  final agentsPath = input.codexAgentsMdPath;
  if (agentsPath != null &&
      FileSystemEntity.typeSync(agentsPath, followLinks: false) ==
          FileSystemEntityType.file) {
    diskItems.add((
      key: ConfigBackupPaths.codexAgentsMdZipPath,
      section: DiffSection.codexAgents,
      displayPath: 'AGENTS.md',
      filePath: agentsPath,
    ));
  }

  // Antigravity custom plugins
  final pluginsRoot = input.pluginsRoot;
  if (pluginsRoot != null &&
      FileSystemEntity.typeSync(pluginsRoot, followLinks: false) ==
          FileSystemEntityType.directory) {
    final pluginDirs = <({String dirName, String path})>[];
    try {
      for (final entity in Directory(pluginsRoot).listSync(followLinks: false)) {
        if (entity is! Directory) continue;
        final dirName = p.basename(entity.path);
        if (dirName.startsWith('.')) continue;
        if (!File(p.join(entity.path, 'plugin.json')).existsSync()) continue;
        final hasReceipt = File(
          p.join(entity.path, '.agy-install.json'),
        ).existsSync();
        if (AntigravityPluginInfo.detectExternalOrMarketplace(
          dirName: dirName,
          hasInstallReceipt: hasReceipt,
        )) {
          continue;
        }
        pluginDirs.add((dirName: dirName, path: entity.path));
      }
    } catch (_) {}
    pluginDirs.sort(
      (a, b) => a.dirName.toLowerCase().compareTo(b.dirName.toLowerCase()),
    );
    for (final plugin in pluginDirs) {
      final entries = PrunedDirWalker.collectFilesSync(
        rootDir: plugin.path,
        skipDotEntries: false,
        useSyncPackFilter: true,
        useSyncIgnore: true,
        sortByRelativePath: true,
      );
      for (final entry in entries) {
        if (ZipPackageMeta.isReservedEntry(entry.relativePosix)) continue;
        diskItems.add((
          key:
              '${ConfigBackupPaths.antigravityPluginsZipDir}/${plugin.dirName}/${entry.relativePosix}',
          section: DiffSection.antigravityPlugins,
          displayPath: '${plugin.dirName}/${entry.relativePosix}',
          filePath: entry.filePath,
        ));
      }
    }
  }

  // Filtered `.antigravity-config`
  final cfg = input.configLayout;
  if (cfg != null) {
    final cfgFile = File(cfg.configJsonPath);
    if (cfgFile.existsSync()) {
      try {
        final sanitized = AntigravityConfigSync.sanitizeConfigJsonForExport(
          cfgFile.readAsStringSync(),
        );
        final bytes = Uint8List.fromList(utf8.encode(sanitized));
        memoryItems.add((
          key:
              '${ConfigBackupPaths.antigravityPluginsZipDir}/${AntigravityConfigSync.bundleDirName}/${AntigravityConfigSync.configJsonRelative}',
          section: DiffSection.antigravityPlugins,
          displayPath:
              '${AntigravityConfigSync.bundleDirName}/${AntigravityConfigSync.configJsonRelative}',
          bytes: bytes,
          sha256Hex: sha256.convert(bytes).toString(),
          localAbsolutePath: cfg.configJsonPath,
        ));
      } on FormatException catch (error) {
        debugPrint('跳过语法无效的 Antigravity config.json：$error');
      }
    }

    for (final spec in [
      (
        dirPath: cfg.sidecarsDir,
        relPrefix:
            '${AntigravityConfigSync.bundleDirName}/${AntigravityConfigSync.sidecarsRelative}',
        isExcluded: AntigravityConfigSync.isSidecarExcluded,
      ),
      (
        dirPath: cfg.pluginDataDir,
        relPrefix:
            '${AntigravityConfigSync.bundleDirName}/${AntigravityConfigSync.pluginDataRelative}',
        isExcluded: AntigravityConfigSync.isPluginDataExcluded,
      ),
    ]) {
      final entries = PrunedDirWalker.collectFilesSync(
        rootDir: spec.dirPath,
        isExcluded: spec.isExcluded,
        sortByRelativePath: true,
      );
      for (final entry in entries) {
        diskItems.add((
          key:
              '${ConfigBackupPaths.antigravityPluginsZipDir}/${spec.relPrefix}/${entry.relativePosix}',
          section: DiffSection.antigravityPlugins,
          displayPath: '${spec.relPrefix}/${entry.relativePosix}',
          filePath: entry.filePath,
        ));
      }
    }
  }

  // Stat & hash all collected disk files against knownStats in the same isolate pass
  final updatedHashes = <String, ({int size, int mtimeMs, String sha256})>{};
  final cacheHitPaths = <String>[];
  final missingPaths = <String>[];
  final keptDiskItems = <_LiveSnapshotDiskItem>[];
  final statsByPath = PrunedDirWalker.statFilesBatchSync([
    for (final item in diskItems) item.filePath,
  ]);

  for (final item in diskItems) {
    final path = item.filePath;
    final stat = statsByPath[path];
    if (stat == null) {
      missingPaths.add(path);
      continue;
    }
    final known = input.knownStats[path];
    if (known != null &&
        known.size == stat.size &&
        known.mtimeMs == stat.mtimeMs) {
      cacheHitPaths.add(path);
      keptDiskItems.add(item);
      continue;
    }
    if (!updatedHashes.containsKey(path)) {
      try {
        final bytes = File(path).readAsBytesSync();
        updatedHashes[path] = (
          size: stat.size,
          mtimeMs: stat.mtimeMs,
          sha256: sha256.convert(bytes).toString(),
        );
      } catch (_) {
        missingPaths.add(path);
        continue;
      }
    }
    keptDiskItems.add(item);
  }

  return (
    diskItems: keptDiskItems,
    memoryItems: memoryItems,
    updatedHashes: updatedHashes,
    cacheHitPaths: cacheHitPaths,
    missingPaths: missingPaths,
  );
}

TextDiffResult? _computeTextDiffIsolate({
  required String itemKey,
  required Uint8List beforeBytes,
  required Uint8List afterBytes,
  required bool maskSecrets,
  required int contextLines,
  Map<String, String> unmaskEnvHashes = const {},
}) {
  bool looksBinaryBytes(Uint8List bytes) {
    final probeLen = bytes.length < 4096 ? bytes.length : 4096;
    for (var i = 0; i < probeLen; i++) {
      if (bytes[i] == 0) return true;
    }
    return false;
  }

  final ext = p.extension(itemKey).toLowerCase();
  if (ChangeDiffService._binaryExtensions.contains(ext) ||
      looksBinaryBytes(beforeBytes) ||
      looksBinaryBytes(afterBytes)) {
    return null;
  }
  var beforeText = utf8.decode(beforeBytes, allowMalformed: true);
  var afterText = utf8.decode(afterBytes, allowMalformed: true);
  if (maskSecrets) {
    beforeText = SecretMasker.maskSensitiveText(itemKey, beforeText);
    afterText = SecretMasker.maskSensitiveText(itemKey, afterText);
  } else if (unmaskEnvHashes.isNotEmpty) {
    for (final entry in unmaskEnvHashes.entries) {
      final maskedLiteral = jsonEncode(entry.key);
      final plainLiteral = jsonEncode(entry.value);
      beforeText = beforeText.replaceAll(maskedLiteral, plainLiteral);
      afterText = afterText.replaceAll(maskedLiteral, plainLiteral);
    }
  }
  return LineDiffEngine.diff(
    beforeText,
    afterText,
    contextLines: contextLines,
  );
}

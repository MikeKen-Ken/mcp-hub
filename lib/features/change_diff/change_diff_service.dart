import 'dart:convert';
import 'dart:io';

import 'package:archive/archive_io.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../../common/agent_platforms.dart';
import '../../common/app_locale.dart';
import '../../common/package_time.dart';
import '../../models/mcp_server_entry.dart';
import '../../services/mcp_paths.dart';
import '../../webdav/zip_directory_codec.dart';
import '../antigravity_plugins/antigravity_plugins.dart';
import '../config_backup/config_backup.dart';
import '../skill_sync/agent_resource_kind.dart';
import '../skill_sync/cursor_hooks_bundle.dart';
import '../skill_sync/skill_target.dart';
import 'diff_models.dart';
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

  Future<void> refreshUncommittedBadge() async {
    try {
      await computeUncommittedDiff();
    } catch (error) {
      debugPrint('刷新未上传变更计数失败: $error');
    }
  }

  Future<ConfigBackupResult> captureSyncBaseline() async {
    final captureEpoch = ++_baselineEpoch;
    final servers = await _loadServers();
    final result = await _baselineStore.capture(servers: servers);
    if (result.ok && captureEpoch == _baselineEpoch) {
      _baselineEpoch++;
      hasSyncBaseline = true;
      lastBaselineAt = DateTime.now().toUtc();
      uncommittedChangeCount = 0;
      _safeNotify();
    }
    return result;
  }

  Future<DiffSummary> computeUncommittedDiff() async {
    _setLoading(true);
    final startEpoch = _baselineEpoch;
    try {
      final baselinePath = _baselineStore.zipPath;
      final baselineExists =
          baselinePath != null && await File(baselinePath).exists();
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

      final capturedAt = await _baselineStore.lastCapturedAt();
      final before = await _readZipSnapshot(baselinePath);
      final servers = await _loadServers();
      final after = await _collectLiveSnapshot(servers);
      final items = _diffMaps(before, after, canRestoreFromBefore: true);

      if (startEpoch == _baselineEpoch) {
        hasSyncBaseline = true;
        lastBaselineAt = capturedAt;
        uncommittedChangeCount = items.length;
      }

      final timeHint = capturedAt == null
          ? ''
          : ' (${formatPackageTime(capturedAt)})';
      return DiffSummary(
        mode: DiffCompareMode.uncommitted,
        beforeLabel: '${tr('上次同步基线', 'Sync Baseline')}$timeHint',
        afterLabel: tr('当前本地配置', 'Current Local Config'),
        computedAt: DateTime.now(),
        hasBaseline: true,
        items: items,
      );
    } finally {
      _setLoading(false);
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
          if (cacheDir != null && await Directory(cacheDir).exists()) {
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
      // - Skill directory is mirrored from cache (empty cache wipes live skills).
      // - Rule on Antigravity is single file GEMINI.md (only overwritten if cache has GEMINI.md).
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
            if (!await cachedGemini.exists()) continue;
            await _addFileEntry(
              file: cachedGemini,
              key: '$zipPrefix/GEMINI.md',
              displayPath: 'GEMINI.md',
              section: section,
              targetMap: after,
              attachLocalPath: false,
            );
            if (livePath != null && await File(livePath).exists()) {
              await _addFileEntry(
                file: File(livePath),
                key: '$zipPrefix/GEMINI.md',
                displayPath: 'GEMINI.md',
                section: section,
                targetMap: before,
                attachLocalPath: true,
              );
            }
            continue;
          }

          if (cacheDir != null && await Directory(cacheDir).exists()) {
            await _collectDirectoryFiles(
              dirPath: cacheDir,
              keyPrefix: zipPrefix,
              displayPrefix: '',
              section: section,
              targetMap: after,
              skipDotSegments: true,
              attachLocalPath: false,
            );
          }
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

      // Antigravity Hook (`hooks.json` + `hooks/`): mirrored on apply.
      final hookTarget = AgentResourceKind.hook.webDavTargets.firstOrNull;
      final hookCacheDir = hookTarget == null
          ? null
          : _cacheResourcePathProvider(AgentResourceKind.hook, hookTarget);
      final hookZipPrefix = ConfigBackupPaths.resourceZipDir(
        AgentResourceKind.hook,
        hookTarget ?? SkillTarget.antigravity,
      );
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
            targetMap: after,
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
            targetMap: after,
            skipDotSegments: true,
            attachLocalPath: false,
          );
        }
      }

      if (hookTarget != null) {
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
          await _collectAntigravityPluginFiles(
            pluginDirPath: plugin.path,
            keyPrefix: keyPrefix,
            displayPrefix: '${plugin.dirName}/',
            targetMap: after,
            attachLocalPath: false,
          );
          if (agyLiveRoot != null) {
            final livePluginDir = p.join(agyLiveRoot, plugin.dirName);
            if (await Directory(livePluginDir).exists()) {
              await _collectAntigravityPluginFiles(
                pluginDirPath: livePluginDir,
                keyPrefix: keyPrefix,
                displayPrefix: '${plugin.dirName}/',
                targetMap: before,
                attachLocalPath: true,
              );
            }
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

    if (_looksBinary(item.key, beforeBytes) ||
        _looksBinary(item.key, afterBytes)) {
      return null;
    }

    var beforeText = utf8.decode(beforeBytes, allowMalformed: true);
    var afterText = utf8.decode(afterBytes, allowMalformed: true);

    if (maskSecrets) {
      beforeText = SecretMasker.maskSensitiveText(item.key, beforeText);
      afterText = SecretMasker.maskSensitiveText(item.key, afterText);
    }

    return LineDiffEngine.diff(
      beforeText,
      afterText,
      contextLines: contextLines,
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

    final targetPath = _resolveLiveTargetPath(item.key);
    if (targetPath == null) {
      return (
        ok: false,
        message: tr(
          '无法解析目标路径：${item.displayPath}',
          'Could not resolve local target path for ${item.displayPath}',
        ),
      );
    }

    try {
      final targetFile = File(targetPath);
      if (item.before == null) {
        if (await targetFile.exists()) {
          await targetFile.delete();
        }
        await refreshUncommittedBadge();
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

      await targetFile.parent.create(recursive: true);
      final configJsonKey =
          '${ConfigBackupPaths.antigravityPluginsZipDir}/${AntigravityConfigSync.bundleDirName}/${AntigravityConfigSync.configJsonRelative}';
      if (item.key == configJsonKey) {
        final incomingRaw = utf8.decode(bytes, allowMalformed: true);
        final existingRaw = await targetFile.exists()
            ? await targetFile.readAsString()
            : null;
        final mergedRaw = AntigravityConfigSync.applyConfigJsonToTarget(
          sourceRaw: incomingRaw,
          existingTargetRaw: existingRaw,
        );
        await targetFile.writeAsString(mergedRaw, flush: true);
      } else {
        await targetFile.writeAsBytes(bytes, flush: true);
      }

      await refreshUncommittedBadge();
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

  Future<Map<String, SnapshotFileEntry>> _collectLiveSnapshot(
    List<McpServerEntry> servers,
  ) async {
    final map = <String, SnapshotFileEntry>{};

    // 1) MCP Catalog (matches ConfigBackupService.exportToZip format)
    final catalogText = const JsonEncoder.withIndent('  ').convert({
      'version': 1,
      'servers': servers.map((s) => s.toJson()).toList(),
    });
    final catalogBytes = Uint8List.fromList(utf8.encode(catalogText));
    map[ConfigBackupPaths.catalogFile] = SnapshotFileEntry(
      key: ConfigBackupPaths.catalogFile,
      section: DiffSection.catalog,
      displayPath: ConfigBackupPaths.catalogFile,
      sizeBytes: catalogBytes.length,
      sha256Hex: sha256.convert(catalogBytes).toString(),
      loadBytes: () async => catalogBytes,
      localAbsolutePath: McpPaths.catalogPath,
    );

    // 2) Primary Skill / Rule resources (Antigravity; supports single-file GEMINI.md or directory)
    for (final resource in AgentResourceKind.values) {
      if (resource == AgentResourceKind.hook) continue;
      for (final target in resource.webDavTargets) {
        final livePath = _liveResourcePathProvider(resource, target);
        if (livePath == null) continue;
        final zipPrefix = ConfigBackupPaths.resourceZipDir(resource, target);
        final section = _sectionForResource(resource);
        final type = FileSystemEntity.typeSync(livePath, followLinks: false);
        if (type == FileSystemEntityType.notFound) continue;
        if (type == FileSystemEntityType.file) {
          await _addFileEntry(
            file: File(livePath),
            key: '$zipPrefix/${p.basename(livePath)}',
            displayPath: p.basename(livePath),
            section: section,
            targetMap: map,
            attachLocalPath: true,
          );
          continue;
        }
        await _collectDirectoryFiles(
          dirPath: livePath,
          keyPrefix: zipPrefix,
          displayPrefix: '',
          section: section,
          targetMap: map,
          skipDotSegments: true,
          attachLocalPath: true,
        );
      }
    }

    // 3) Primary Hooks (`hooks.json` + `hooks/`)
    final hooksLayout = _cursorHooksLayoutProvider();
    final hookTarget = AgentResourceKind.hook.webDavTargets.firstOrNull;
    if (hooksLayout != null && hookTarget != null) {
      final hookZipPrefix = ConfigBackupPaths.resourceZipDir(
        AgentResourceKind.hook,
        hookTarget,
      );
      final jsonFile = File(hooksLayout.hooksJsonPath);
      if (await jsonFile.exists()) {
        await _addFileEntry(
          file: jsonFile,
          key: '$hookZipPrefix/${CursorHooksBundle.jsonFileName}',
          displayPath: CursorHooksBundle.jsonFileName,
          section: DiffSection.hook,
          targetMap: map,
          attachLocalPath: true,
        );
      }
      if (await Directory(hooksLayout.hooksDirectoryPath).exists()) {
        await _collectDirectoryFiles(
          dirPath: hooksLayout.hooksDirectoryPath,
          keyPrefix: '$hookZipPrefix/${CursorHooksBundle.scriptsDirName}',
          displayPrefix: '${CursorHooksBundle.scriptsDirName}/',
          section: DiffSection.hook,
          targetMap: map,
          skipDotSegments: true,
          attachLocalPath: true,
        );
      }
    }

    // 4) Codex AGENTS.md
    final agentsMd = _codexAgentsMdPathProvider();
    if (agentsMd != null) {
      final agentsFile = File(agentsMd);
      if (await agentsFile.exists()) {
        await _addFileEntry(
          file: agentsFile,
          key: ConfigBackupPaths.codexAgentsMdZipPath,
          displayPath: 'AGENTS.md',
          section: DiffSection.codexAgents,
          targetMap: map,
          attachLocalPath: true,
        );
      }
    }

    // 5) Antigravity custom plugins + filtered `.antigravity-config`
    final pluginsRoot = _antigravityPluginsPathProvider();
    if (pluginsRoot != null && await Directory(pluginsRoot).exists()) {
      final discovered = await AntigravityPluginInfo.scanDirectory(pluginsRoot);
      for (final plugin in discovered) {
        if (plugin.isExternalOrMarketplace) continue;
        await _collectAntigravityPluginFiles(
          pluginDirPath: plugin.path,
          keyPrefix:
              '${ConfigBackupPaths.antigravityPluginsZipDir}/${plugin.dirName}',
          displayPrefix: '${plugin.dirName}/',
          targetMap: map,
          attachLocalPath: true,
        );
      }
    }

    final configLayout = _antigravityConfigLayoutProvider();
    if (configLayout != null &&
        await AntigravityConfigSync.hasLocalConfig(configLayout)) {
      await AntigravityConfigSync.visitFilteredFiles(
        layout: configLayout,
        zipPrefix: ConfigBackupPaths.antigravityPluginsZipDir,
        onEntry: (zipPath, bytes) async {
          final byteList = Uint8List.fromList(bytes);
          final relDisplay = zipPath.startsWith(
            '${ConfigBackupPaths.antigravityPluginsZipDir}/',
          )
              ? zipPath.substring(
                  ConfigBackupPaths.antigravityPluginsZipDir.length + 1,
                )
              : zipPath;
          map[zipPath] = SnapshotFileEntry(
            key: zipPath,
            section: DiffSection.antigravityPlugins,
            displayPath: relDisplay,
            sizeBytes: byteList.length,
            sha256Hex: sha256.convert(byteList).toString(),
            loadBytes: () async => byteList,
            localAbsolutePath: _resolveAntigravityConfigDiskPath(
              zipPath,
              configLayout,
            ),
          );
        },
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
  ) async {
    final bytes = await File(zipPath).readAsBytes();
    final archive = ZipDecoder().decodeBytes(bytes);

    String rootPrefix = '';
    for (final entry in archive) {
      if (!entry.isFile) continue;
      final normalized = entry.name.replaceAll('\\', '/');
      if (normalized == ConfigBackupManifest.fileName) {
        rootPrefix = '';
        break;
      }
      if (normalized.endsWith('/${ConfigBackupManifest.fileName}')) {
        rootPrefix = normalized.substring(
          0,
          normalized.length - ConfigBackupManifest.fileName.length,
        );
        break;
      }
    }

    final map = <String, SnapshotFileEntry>{};
    for (final entry in archive) {
      if (!entry.isFile) continue;
      var normalized = entry.name.replaceAll('\\', '/');
      if (rootPrefix.isNotEmpty) {
        if (!normalized.startsWith(rootPrefix)) continue;
        normalized = normalized.substring(rootPrefix.length);
      }
      if (normalized.isEmpty || normalized == ConfigBackupManifest.fileName) {
        continue;
      }
      final mapped = _classifyKey(normalized);
      if (mapped == null) continue;

      final data = Uint8List.fromList(entry.content as List<int>);
      map[normalized] = SnapshotFileEntry(
        key: normalized,
        section: mapped.section,
        displayPath: mapped.displayPath,
        sizeBytes: data.length,
        sha256Hex: sha256.convert(data).toString(),
        loadBytes: () async => data,
        localAbsolutePath: _resolveLiveTargetPath(normalized),
      );
    }
    return map;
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
    final entries = await const ZipDirectoryCodec().collectDirectoryEntries(
      sourceDir: dirPath,
      skipDotEntries: skipDotSegments,
      useSyncPackFilter: useSyncPackFilter,
    );
    for (final entry in entries) {
      await _addFileEntry(
        file: File(entry.filePath!),
        key: '$keyPrefix/${entry.relativePath}',
        displayPath: '$displayPrefix${entry.relativePath}',
        section: section,
        targetMap: targetMap,
        attachLocalPath: attachLocalPath,
      );
    }
  }

  Future<void> _collectAntigravityPluginFiles({
    required String pluginDirPath,
    required String keyPrefix,
    required String displayPrefix,
    required Map<String, SnapshotFileEntry> targetMap,
    required bool attachLocalPath,
  }) async {
    final entries = await const ZipDirectoryCodec().collectDirectoryEntries(
      sourceDir: pluginDirPath,
      skipDotEntries: false,
      useSyncPackFilter: true,
    );
    for (final entry in entries) {
      await _addFileEntry(
        file: File(entry.filePath!),
        key: '$keyPrefix/${entry.relativePath}',
        displayPath: '$displayPrefix${entry.relativePath}',
        section: DiffSection.antigravityPlugins,
        targetMap: targetMap,
        attachLocalPath: attachLocalPath,
      );
    }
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
    final root = Directory(dirPath);
    if (!await root.exists()) return;
    await for (final entity in root.list(recursive: true, followLinks: false)) {
      if (entity is! File) continue;
      final relSegments = p.split(p.relative(entity.path, from: root.path));
      if (isExcluded(relSegments, isDirectory: false)) continue;
      final relPosix = p.posix.joinAll(relSegments);
      await _addFileEntry(
        file: entity,
        key: '$keyPrefix/$relPosix',
        displayPath: '$displayPrefix$relPosix',
        section: section,
        targetMap: targetMap,
        attachLocalPath: attachLocalPath,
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
  }) async {
    final digest = await _hashFile(file);
    final length = await file.length();
    final path = file.path;
    targetMap[key] = SnapshotFileEntry(
      key: key,
      section: section,
      displayPath: displayPath,
      sizeBytes: length,
      sha256Hex: digest,
      loadBytes: () async {
        final f = File(path);
        if (!await f.exists()) return null;
        return f.readAsBytes();
      },
      localAbsolutePath: attachLocalPath ? path : _resolveLiveTargetPath(key),
    );
  }

  Future<String> _hashFile(File file) async {
    final digest = await sha256.bind(file.openRead()).first;
    return digest.toString();
  }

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
    if (key == ConfigBackupPaths.codexAgentsMdZipPath) {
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

  String? _resolveLiveTargetPath(String key) {
    if (key == ConfigBackupPaths.catalogFile) {
      return McpPaths.catalogPath;
    }
    if (key == ConfigBackupPaths.codexAgentsMdZipPath) {
      return _codexAgentsMdPathProvider();
    }

    final agyPrefix = '${ConfigBackupPaths.antigravityPluginsZipDir}/';
    if (key.startsWith(agyPrefix)) {
      final rel = key.substring(agyPrefix.length);
      final configBundlePrefix = '${AntigravityConfigSync.bundleDirName}/';
      if (rel.startsWith(configBundlePrefix)) {
        final layout = _antigravityConfigLayoutProvider();
        if (layout == null) return null;
        return _resolveAntigravityConfigDiskPath(key, layout);
      }
      final pluginsRoot = _antigravityPluginsPathProvider();
      if (pluginsRoot == null) return null;
      return _safeJoin(pluginsRoot, rel);
    }

    for (final hookTarget in [SkillTarget.antigravity, SkillTarget.cursor]) {
      final hookPrefix =
          '${ConfigBackupPaths.resourceZipDir(AgentResourceKind.hook, hookTarget)}/';
      if (key.startsWith(hookPrefix)) {
        final layout = _cursorHooksLayoutProvider();
        if (layout == null) return null;
        final rel = key.substring(hookPrefix.length);
        if (rel == CursorHooksBundle.jsonFileName) {
          return layout.hooksJsonPath;
        }
        final scriptsPrefix = '${CursorHooksBundle.scriptsDirName}/';
        if (rel.startsWith(scriptsPrefix)) {
          return _safeJoin(
            layout.hooksDirectoryPath,
            rel.substring(scriptsPrefix.length),
          );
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
              return base;
            }
            return null;
          }
          return _safeJoin(base, rel);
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

  bool _looksBinary(String key, Uint8List bytes) {
    if (_isBinaryExtension(key)) return true;
    final probeLen = bytes.length < 4096 ? bytes.length : 4096;
    for (var i = 0; i < probeLen; i++) {
      if (bytes[i] == 0) return true;
    }
    return false;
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
    super.dispose();
  }
}

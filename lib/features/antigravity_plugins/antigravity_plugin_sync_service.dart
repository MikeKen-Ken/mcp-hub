import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:webdav_client/webdav_client.dart' hide File;

import '../../common/app_locale.dart';
import '../../common/package_time.dart';
import '../../common/sync_progress.dart';
import '../../common/writable_temp.dart';
import '../../services/mcp_paths.dart';
import '../../webdav/package_version_store.dart';
import '../../webdav/webdav_config.dart';
import '../../webdav/webdav_zip_paths.dart';
import '../../webdav/webdav_zip_transfer.dart';
import '../../webdav/zip_directory_codec.dart';
import '../../webdav/zip_package_meta.dart';
import '../skill_sync/skill_sync_result.dart';
import '../sync_status/sync_status.dart';
import 'antigravity_plugin_deps.dart';
import 'antigravity_plugin_entry.dart';
import 'antigravity_plugin_pack_filter.dart';

/// Cross-machine WebDAV sync and non-destructive local deployment for
/// Antigravity custom plugins (`~/.gemini/config/plugins/`).
class AntigravityPluginSyncService extends ChangeNotifier {
  AntigravityPluginSyncService({
    required this.loadConfig,
    String? Function()? pluginsDirProvider,
    String? Function()? cacheDirProvider,
    WebDavZipTransfer? zipTransfer,
    ZipDirectoryCodec? zipCodec,
    PackageVersionStore? versionStore,
    this.attemptStore,
    AntigravityPluginSelectionStore? selectionStore,
    AntigravityPluginDeps? depsInstaller,
  }) : _pluginsDirProvider =
           pluginsDirProvider ?? (() => McpPaths.antigravityPluginsPath),
       _cacheDirProvider =
           cacheDirProvider ?? (() => McpPaths.antigravityPluginsCachePath),
       _zipTransfer = zipTransfer ?? WebDavZipTransfer(),
       _zipCodec = zipCodec ?? const ZipDirectoryCodec(),
       _versionStore = versionStore ?? PackageVersionStore(),
       _selectionStore = selectionStore ?? AntigravityPluginSelectionStore(),
       _depsInstaller = depsInstaller ?? const AntigravityPluginDeps();

  final Future<WebDavConfig> Function() loadConfig;
  final String? Function() _pluginsDirProvider;
  final String? Function() _cacheDirProvider;
  final WebDavZipTransfer _zipTransfer;
  final ZipDirectoryCodec _zipCodec;
  final PackageVersionStore _versionStore;
  final LastSyncAttemptStore? attemptStore;
  final AntigravityPluginSelectionStore _selectionStore;
  final AntigravityPluginDeps _depsInstaller;

  SkillSyncStatus status = SkillSyncStatus.idle;
  List<AntigravityPluginInfo> plugins = const [];
  List<String> cachedPluginNames = const [];
  DateTime? uploadedAt;
  SyncProgress? progress;
  String? lastMessage;
  String? lastError;

  String? get pluginsDir => _pluginsDirProvider();
  String? get cacheDir => _cacheDirProvider();

  Set<String> get selectedDirNames => {
    for (final plugin in plugins)
      if (_selectionStore.isSelected(plugin)) plugin.dirName,
  };

  bool isSelected(AntigravityPluginInfo plugin) =>
      _selectionStore.isSelected(plugin);

  void hydrateUploadedAt(DateTime? time) {
    uploadedAt = time;
  }

  Future<void> initialize() async {
    await _selectionStore.load();
    await refreshLocalPlugins();
  }

  Future<void> refreshLocalPlugins() async {
    final pDir = _pluginsDirProvider();
    final cDir = _cacheDirProvider();
    plugins = pDir == null
        ? const []
        : await AntigravityPluginInfo.scanDirectory(pDir);
    cachedPluginNames = cDir == null
        ? const []
        : (await AntigravityPluginInfo.scanDirectory(cDir))
              .map((e) => e.dirName)
              .toList();
    notifyListeners();
  }

  Future<void> setPluginSelected(String dirName, bool selected) async {
    await _selectionStore.setSelected(dirName, selected);
    notifyListeners();
  }

  Future<DateTime?> peekRemoteUploadedAt() async {
    final config = await loadConfig();
    if (!config.enabled || !config.isConfigured) return null;
    final client = _zipTransfer.clientFor(config);
    if (client == null) return null;
    return _zipTransfer.readRemoteModifiedAt(
      client: client,
      remotePath: WebDavZipPaths.antigravityPluginsZip(config),
    );
  }

  Future<SkillSyncResult> pushToWebDav() => _run(
    activity: tr('上传', 'Upload'),
    action: (client, config) async {
      await refreshLocalPlugins();
      final pDir = _pluginsDirProvider();
      final selected = selectedDirNames;
      if (pDir == null) {
        throw StateError(tr('当前平台不支持插件同步', 'Plugin sync unsupported on this platform'));
      }
      if (selected.isEmpty) {
        return SkillSyncResult(
          ok: false,
          recordAttempt: false,
          message: tr(
            '未勾选任何要同步的 Antigravity 插件，已跳过上传（避免清空远端）',
            'No Antigravity plugins selected for sync; upload skipped to avoid clearing remote',
          ),
        );
      }

      progress = SyncProgress(
        label: tr('正在打包 Antigravity 插件', 'Packaging Antigravity plugins'),
        current: 0,
        total: 2,
      );
      notifyListeners();

      final staging = await WritableTemp.createDir('mcp_hub_ag_plugins_push');
      final zipFile = await _zipTransfer.createTempFile('mcp_hub_ag_plugins', '.zip');
      try {
        var copiedFiles = 0;
        for (final dirName in selected) {
          copiedFiles += await AntigravityPluginPackFilter.copyFilteredDirectory(
            sourceDir: p.join(pDir, dirName),
            targetDir: p.join(staging.path, dirName),
          );
        }
        final meta = ZipPackageMeta(uploadedAt: DateTime.now().toUtc());
        await _zipCodec.packDirectory(
          sourceDir: staging.path,
          zipPath: zipFile.path,
          skipDotEntries: false,
          shouldSkip: AntigravityPluginPackFilter.shouldSkipRelativePath,
          extraEntries: {ZipPackageMeta.entryName: meta.toUtf8Json()},
        );

        progress = SyncProgress(
          label: tr('正在上传插件压缩包', 'Uploading plugin archive'),
          current: 1,
          total: 2,
        );
        notifyListeners();

        final remoteZip = WebDavZipPaths.antigravityPluginsZip(config);
        await _zipTransfer.uploadFile(
          client: client,
          localPath: zipFile.path,
          remotePath: remoteZip,
        );
        await _rememberUploadedAt(meta.uploadedAt);
        return SkillSyncResult(
          ok: true,
          pushedFiles: copiedFiles,
          packageCount: selected.length,
          message: tr(
            '已上传 ${selected.length} 个 Antigravity 插件（$copiedFiles 个文件，已自动排除 node_modules/.data）→ $remoteZip',
            'Uploaded ${selected.length} Antigravity plugins ($copiedFiles files, excluded node_modules/.data) → $remoteZip',
          ),
        );
      } finally {
        await _safeDeleteDir(staging);
        await _safeDeleteFile(zipFile);
      }
    },
  );

  Future<SkillSyncResult> pullFromWebDav({bool allowMissingRemote = false}) =>
      _run(
        activity: tr('下载', 'Download'),
        action: (client, config) async {
          final cDir = _cacheDirProvider();
          if (cDir == null) {
            throw StateError(tr('当前平台不支持插件同步', 'Plugin sync unsupported on this platform'));
          }
          final remoteZip = WebDavZipPaths.antigravityPluginsZip(config);
          final remoteMod = await _zipTransfer.readRemoteModifiedAt(
            client: client,
            remotePath: remoteZip,
          );
          final bytes = await _zipTransfer.downloadBytes(
            client: client,
            remotePath: remoteZip,
          );
          if (bytes == null) {
            return SkillSyncResult(
              ok: allowMissingRemote,
              recordAttempt: false,
              message: tr(
                '远端暂无 Antigravity 插件包（$remoteZip）',
                'No remote Antigravity plugin archive found ($remoteZip)',
              ),
            );
          }

          final meta = ZipPackageMeta.fromArchiveBytes(bytes);
          final files = await _zipCodec.extractBytes(
            zipBytes: bytes,
            targetDir: cDir,
            wipeTarget: true,
            skipDotEntries: false,
          );
          final stamp = meta?.uploadedAt ?? remoteMod;
          await _rememberUploadedAt(stamp);
          await refreshLocalPlugins();
          return SkillSyncResult(
            ok: true,
            pulledFiles: files,
            packageCount: cachedPluginNames.length,
            message: tr(
              '已下载 ${cachedPluginNames.length} 个 Antigravity 插件到缓存（$files 个文件${stamp == null ? '' : '，版本 ${formatPackageTime(stamp)}'}）',
              'Downloaded ${cachedPluginNames.length} Antigravity plugins to cache ($files files)',
            ),
          );
        },
      );

  Future<SkillSyncResult> mergeFromWebDav({bool allowMissingRemote = false}) =>
      _run(
        activity: tr('合并', 'Merge'),
        action: (client, config) async {
          await refreshLocalPlugins();
          final pDir = _pluginsDirProvider();
          final cDir = _cacheDirProvider();
          if (pDir == null || cDir == null) {
            throw StateError(tr('当前平台不支持插件同步', 'Plugin sync unsupported on this platform'));
          }

          await Directory(cDir).create(recursive: true);
          for (final dirName in selectedDirNames) {
            await AntigravityPluginPackFilter.copyFilteredDirectory(
              sourceDir: p.join(pDir, dirName),
              targetDir: p.join(cDir, dirName),
            );
          }

          final remoteZip = WebDavZipPaths.antigravityPluginsZip(config);
          final remoteMod = await _zipTransfer.readRemoteModifiedAt(
            client: client,
            remotePath: remoteZip,
          );
          final bytes = await _zipTransfer.downloadBytes(
            client: client,
            remotePath: remoteZip,
          );
          if (bytes == null) {
            await refreshLocalPlugins();
            return SkillSyncResult(
              ok: allowMissingRemote,
              recordAttempt: false,
              packageCount: cachedPluginNames.length,
              message: tr(
                '远端暂无 Antigravity 插件包，已保留本地缓存项',
                'No remote Antigravity plugin archive; kept local cache items',
              ),
            );
          }

          final meta = ZipPackageMeta.fromArchiveBytes(bytes);
          final files = await _zipCodec.extractBytes(
            zipBytes: bytes,
            targetDir: cDir,
            wipeTarget: false,
            skipDotEntries: false,
          );
          final stamp = meta?.uploadedAt ?? remoteMod;
          await _rememberUploadedAt(stamp);
          await refreshLocalPlugins();
          return SkillSyncResult(
            ok: true,
            pulledFiles: files,
            packageCount: cachedPluginNames.length,
            message: tr(
              '已合并 Antigravity 插件到缓存（写入 $files 个文件，当前缓存 ${cachedPluginNames.length} 个插件）',
              'Merged Antigravity plugins into cache ($files files, ${cachedPluginNames.length} plugins cached)',
            ),
          );
        },
      );

  /// Deploys cached plugins into `~/.gemini/config/plugins/<name>/` without
  /// touching unrelated marketplace plugins or existing `.data/` state.
  Future<SkillSyncResult> applyFromCache({bool autoInstallDeps = true}) async {
    if (status == SkillSyncStatus.syncing) {
      return SkillSyncResult(
        ok: false,
        message: tr('已有插件同步任务进行中，请稍候', 'Plugin sync is already in progress'),
      );
    }
    status = SkillSyncStatus.syncing;
    lastError = null;
    progress = SyncProgress(
      label: tr('正在应用 Antigravity 插件', 'Applying Antigravity plugins'),
    );
    notifyListeners();

    try {
      final pDir = _pluginsDirProvider();
      final cDir = _cacheDirProvider();
      if (pDir == null || cDir == null) {
        throw StateError(tr('当前平台不支持插件应用', 'Plugin apply unsupported on this platform'));
      }
      final cached = await AntigravityPluginInfo.scanDirectory(cDir);
      if (cached.isEmpty) {
        final msg = tr(
          '插件缓存为空，请先从 WebDAV 下载或合并插件包',
          'Plugin cache is empty; download or merge from WebDAV first',
        );
        lastMessage = msg;
        status = SkillSyncStatus.success;
        progress = null;
        notifyListeners();
        return SkillSyncResult(ok: true, message: msg);
      }

      await Directory(pDir).create(recursive: true);
      var totalFiles = 0;
      var installedDeps = 0;
      final depWarnings = <String>[];

      for (final item in cached) {
        final targetPluginDir = p.join(pDir, item.dirName);
        totalFiles += await _replacePluginPreservingRuntime(
          sourcePluginDir: item.path,
          targetPluginDir: targetPluginDir,
        );
        if (autoInstallDeps) {
          final depRes = await _depsInstaller.ensureDependenciesInstalled(
            targetPluginDir,
          );
          if (depRes.ran) {
            if (depRes.ok) {
              installedDeps += 1;
            } else if (depRes.message.isNotEmpty) {
              depWarnings.add(depRes.message);
            }
          }
        }
      }

      await refreshLocalPlugins();
      final ok = depWarnings.isEmpty;
      final warnText = depWarnings.isEmpty ? '' : '；${depWarnings.join('；')}';
      final msg = tr(
        '已应用 ${cached.length} 个 Antigravity 插件（$totalFiles 个文件，自动安装依赖 $installedDeps 个；已保留市场插件与 .data 数据$warnText）',
        'Applied ${cached.length} Antigravity plugins ($totalFiles files, installed deps for $installedDeps; marketplace plugins & .data preserved$warnText)',
      );
      lastMessage = msg;
      lastError = ok ? null : warnText;
      status = ok ? SkillSyncStatus.success : SkillSyncStatus.error;
      progress = null;
      notifyListeners();
      return SkillSyncResult(
        ok: ok,
        deployedFiles: totalFiles,
        packageCount: cached.length,
        message: msg,
      );
    } catch (error) {
      lastError = '$error';
      lastMessage = lastError;
      status = SkillSyncStatus.error;
      progress = null;
      notifyListeners();
      return SkillSyncResult(ok: false, message: lastError!);
    }
  }

  Future<int> _replacePluginPreservingRuntime({
    required String sourcePluginDir,
    required String targetPluginDir,
  }) async {
    final target = Directory(targetPluginDir);
    if (await target.exists()) {
      await for (final entity in target.list(followLinks: false)) {
        final name = p.basename(entity.path).toLowerCase();
        if (name == '.data' || name == 'node_modules') continue;
        await entity.delete(recursive: true);
      }
    } else {
      await target.create(recursive: true);
    }
    return AntigravityPluginPackFilter.copyFilteredDirectory(
      sourceDir: sourcePluginDir,
      targetDir: targetPluginDir,
    );
  }

  Future<SkillSyncResult> _run({
    required String activity,
    required Future<SkillSyncResult> Function(Client client, WebDavConfig config)
    action,
  }) async {
    if (status == SkillSyncStatus.syncing) {
      return SkillSyncResult(
        ok: false,
        message: tr('已有插件同步任务进行中，请稍候', 'Plugin sync is already in progress'),
      );
    }
    status = SkillSyncStatus.syncing;
    lastError = null;
    progress = SyncProgress(label: '$activity Antigravity 插件');
    notifyListeners();

    try {
      final config = await loadConfig();
      if (!config.enabled || !config.isConfigured) {
        throw StateError(tr('请先配置并启用 WebDAV', 'Configure and enable WebDAV first'));
      }
      final client = _zipTransfer.clientFor(config);
      if (client == null) {
        throw StateError(tr('WebDAV 未配置完整', 'WebDAV is not fully configured'));
      }
      final result = await action(client, config);
      lastMessage = result.message;
      lastError = result.ok ? null : result.message;
      status = result.ok ? SkillSyncStatus.success : SkillSyncStatus.error;
      if (result.recordAttempt) {
        await attemptStore?.record(
          LastSyncAttemptKeys.antigravityPlugins,
          ok: result.ok,
        );
      }
      progress = null;
      notifyListeners();
      return result;
    } catch (error) {
      lastError = '$error';
      lastMessage = lastError;
      status = SkillSyncStatus.error;
      await attemptStore?.record(
        LastSyncAttemptKeys.antigravityPlugins,
        ok: false,
      );
      progress = null;
      notifyListeners();
      return SkillSyncResult(ok: false, message: lastError!);
    }
  }

  Future<void> _rememberUploadedAt(DateTime? time) async {
    if (time == null) return;
    uploadedAt = time;
    await _versionStore.save(PackageVersionStore.antigravityPluginsKey, time);
  }

  Future<void> _safeDeleteDir(Directory dir) async {
    try {
      if (await dir.exists()) await dir.delete(recursive: true);
    } catch (_) {}
  }

  Future<void> _safeDeleteFile(File file) async {
    try {
      if (await file.exists()) await file.delete();
    } catch (_) {}
  }
}

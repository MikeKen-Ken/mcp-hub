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
import 'antigravity_config_sync.dart';
import 'antigravity_plugin_deps.dart';
import 'antigravity_plugin_entry.dart';
import 'antigravity_plugin_pack_filter.dart';

/// Cross-machine WebDAV sync and non-destructive local deployment for
/// Antigravity custom plugins (`~/.gemini/config/plugins/`) and config
/// (`~/.gemini/config/config.json`, `sidecars/`, `antigravity/plugin_data/`).
class AntigravityPluginSyncService extends ChangeNotifier {
  AntigravityPluginSyncService({
    required this.loadConfig,
    String? Function()? pluginsDirProvider,
    String? Function()? cacheDirProvider,
    AntigravityConfigLayout? Function()? configLayoutProvider,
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
       _configLayoutProvider =
           configLayoutProvider ??
           (pluginsDirProvider != null
               ? (() => null)
               : AntigravityConfigLayout.desktopDefault),
       _zipTransfer = zipTransfer ?? WebDavZipTransfer(),
       _zipCodec = zipCodec ?? const ZipDirectoryCodec(),
       _versionStore = versionStore ?? PackageVersionStore(),
       _selectionStore = selectionStore ?? AntigravityPluginSelectionStore(),
       _depsInstaller = depsInstaller ?? const AntigravityPluginDeps();

  final Future<WebDavConfig> Function() loadConfig;
  final String? Function() _pluginsDirProvider;
  final String? Function() _cacheDirProvider;
  final AntigravityConfigLayout? Function() _configLayoutProvider;
  final WebDavZipTransfer _zipTransfer;
  final ZipDirectoryCodec _zipCodec;
  final PackageVersionStore _versionStore;
  final LastSyncAttemptStore? attemptStore;
  final AntigravityPluginSelectionStore _selectionStore;
  final AntigravityPluginDeps _depsInstaller;

  SkillSyncStatus status = SkillSyncStatus.idle;
  List<AntigravityPluginInfo> plugins = const [];
  List<String> cachedPluginNames = const [];
  bool hasLocalConfig = false;
  bool hasCachedConfig = false;
  DateTime? uploadedAt;
  SyncProgress? progress;
  String? lastMessage;
  String? lastError;
  bool _disposed = false;

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }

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
    hasLocalConfig = await AntigravityConfigSync.hasLocalConfig(
      _configLayoutProvider(),
    );
    hasCachedConfig =
        cDir != null &&
        await Directory(
          p.join(cDir, AntigravityConfigSync.bundleDirName),
        ).exists();
    _notify();
  }

  Future<void> setPluginSelected(String dirName, bool selected) async {
    await _selectionStore.setSelected(dirName, selected);
    _notify();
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
      final configLayout = _configLayoutProvider();
      final hasConfig = await AntigravityConfigSync.hasLocalConfig(configLayout);
      if (pDir == null) {
        throw StateError(tr('当前平台不支持插件同步', 'Plugin sync unsupported on this platform'));
      }
      if (selected.isEmpty && !hasConfig) {
        return SkillSyncResult(
          ok: false,
          recordAttempt: false,
          message: tr(
            '未勾选任何要同步的 Antigravity 插件且未发现本机配置，已跳过上传（避免清空远端）',
            'No Antigravity plugins selected and no local config found; upload skipped to avoid clearing remote',
          ),
        );
      }

      progress = SyncProgress(
        label: tr('正在打包 Antigravity 插件与配置', 'Packaging Antigravity plugins & config'),
        current: 0,
        total: 2,
      );
      _notify();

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
        var configFiles = 0;
        if (configLayout != null && hasConfig) {
          configFiles = await AntigravityConfigSync.collectToBundleDir(
            layout: configLayout,
            targetConfigBundleDir: p.join(
              staging.path,
              AntigravityConfigSync.bundleDirName,
            ),
          );
          copiedFiles += configFiles;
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
          label: tr('正在上传插件与配置压缩包', 'Uploading plugin & config archive'),
          current: 1,
          total: 2,
        );
        _notify();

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
            '已上传 ${selected.length} 个 Antigravity 插件与配置（共 $copiedFiles 个文件，含配置 $configFiles 个，已过滤二进制/node_modules/凭据）→ $remoteZip',
            'Uploaded ${selected.length} Antigravity plugins & config ($copiedFiles files, $configFiles config files; excluded binaries/node_modules/credentials) → $remoteZip',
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
              recordAttempt: !allowMissingRemote,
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
          final cfgHint = hasCachedConfig
              ? tr('（含插件与全局配置）', ' (including config)')
              : '';
          return SkillSyncResult(
            ok: true,
            pulledFiles: files,
            packageCount: cachedPluginNames.length,
            message: tr(
              '已下载 ${cachedPluginNames.length} 个 Antigravity 插件到缓存$cfgHint（$files 个文件${stamp == null ? '' : '，版本 ${formatPackageTime(stamp)}'}）',
              'Downloaded ${cachedPluginNames.length} Antigravity plugins to cache$cfgHint ($files files)',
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
          final configLayout = _configLayoutProvider();
          if (configLayout != null &&
              await AntigravityConfigSync.hasLocalConfig(configLayout)) {
            final localConfigStaging = await WritableTemp.createDir(
              'mcp_hub_ag_cfg_local',
            );
            try {
              await AntigravityConfigSync.collectToBundleDir(
                layout: configLayout,
                targetConfigBundleDir: localConfigStaging.path,
              );
              await AntigravityConfigSync.mergeIntoBundleDir(
                sourceConfigBundleDir: localConfigStaging.path,
                targetConfigBundleDir: p.join(
                  cDir,
                  AntigravityConfigSync.bundleDirName,
                ),
              );
            } finally {
              await _safeDeleteDir(localConfigStaging);
            }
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
              recordAttempt: !allowMissingRemote,
              packageCount: cachedPluginNames.length,
              message: tr(
                '远端暂无 Antigravity 插件包，已保留本地缓存项',
                'No remote Antigravity plugin archive; kept local cache items',
              ),
            );
          }

          final meta = ZipPackageMeta.fromArchiveBytes(bytes);
          final remoteStaging = await WritableTemp.createDir(
            'mcp_hub_ag_plugins_merge',
          );
          var files = 0;
          try {
            files = await _zipCodec.extractBytes(
              zipBytes: bytes,
              targetDir: remoteStaging.path,
              wipeTarget: true,
              skipDotEntries: false,
            );
            final remoteConfigDir = Directory(
              p.join(remoteStaging.path, AntigravityConfigSync.bundleDirName),
            );
            if (await remoteConfigDir.exists()) {
              await AntigravityConfigSync.mergeIntoBundleDir(
                sourceConfigBundleDir: remoteConfigDir.path,
                targetConfigBundleDir: p.join(
                  cDir,
                  AntigravityConfigSync.bundleDirName,
                ),
              );
            }
            await for (final entity in remoteStaging.list(followLinks: false)) {
              if (entity is! Directory) continue;
              final name = p.basename(entity.path);
              if (name == AntigravityConfigSync.bundleDirName ||
                  name.startsWith('.')) {
                continue;
              }
              await AntigravityPluginPackFilter.copyFilteredDirectory(
                sourceDir: entity.path,
                targetDir: p.join(cDir, name),
              );
            }
          } finally {
            await _safeDeleteDir(remoteStaging);
          }
          final stamp = meta?.uploadedAt ?? remoteMod;
          await _rememberUploadedAt(stamp);
          await refreshLocalPlugins();
          return SkillSyncResult(
            ok: true,
            pulledFiles: files,
            packageCount: cachedPluginNames.length,
            message: tr(
              '已合并 Antigravity 插件与配置到缓存（写入 $files 个文件，当前缓存 ${cachedPluginNames.length} 个插件）',
              'Merged Antigravity plugins & config into cache ($files files, ${cachedPluginNames.length} plugins cached)',
            ),
          );
        },
      );

  /// Deploys cached plugins into `~/.gemini/config/plugins/<name>/` and cached
  /// Antigravity config into `~/.gemini/` without touching unrelated marketplace
  /// plugins, `.data/`, binaries, credentials, or `remoteControlHostname`.
  Future<SkillSyncResult> applyFromCache({
    bool autoInstallDeps = true,
    bool skipIfCacheEmpty = false,
  }) async {
    if (status == SkillSyncStatus.syncing) {
      return SkillSyncResult(
        ok: false,
        message: tr('已有插件同步任务进行中，请稍候', 'Plugin sync is already in progress'),
      );
    }
    status = SkillSyncStatus.syncing;
    lastError = null;
    progress = SyncProgress(
      label: tr('正在应用 Antigravity 插件与配置', 'Applying Antigravity plugins & config'),
    );
    _notify();

    try {
      final pDir = _pluginsDirProvider();
      final cDir = _cacheDirProvider();
      if (pDir == null || cDir == null) {
        throw StateError(tr('当前平台不支持插件应用', 'Plugin apply unsupported on this platform'));
      }
      final cached = await AntigravityPluginInfo.scanDirectory(cDir);
      final cachedConfigDir = p.join(
        cDir,
        AntigravityConfigSync.bundleDirName,
      );
      final cachedHasConfig = await Directory(cachedConfigDir).exists();
      if (cached.isEmpty && !cachedHasConfig) {
        final msg = skipIfCacheEmpty
            ? ''
            : tr(
                '插件与配置缓存为空，请先从 WebDAV 下载或合并',
                'Plugin & config cache is empty; download or merge from WebDAV first',
              );
        lastMessage = msg.isEmpty ? null : msg;
        status = SkillSyncStatus.success;
        progress = null;
        _notify();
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

      var appliedConfigFiles = 0;
      final configLayout = _configLayoutProvider();
      if (cachedHasConfig && configLayout != null) {
        appliedConfigFiles = await AntigravityConfigSync.applyToLocal(
          sourceConfigBundleDir: cachedConfigDir,
          layout: configLayout,
        );
        totalFiles += appliedConfigFiles;
      }

      await refreshLocalPlugins();
      final ok = depWarnings.isEmpty;
      final warnText = depWarnings.isEmpty ? '' : '；${depWarnings.join('；')}';
      final configHint = appliedConfigFiles > 0
          ? tr('，应用配置 $appliedConfigFiles 个', ', applied $appliedConfigFiles config files')
          : '';
      final msg = tr(
        '已应用 ${cached.length} 个 Antigravity 插件（$totalFiles 个文件$configHint，自动安装依赖 $installedDeps 个；已保留市场插件、二进制与本机凭据$warnText）',
        'Applied ${cached.length} Antigravity plugins ($totalFiles files$configHint, installed deps for $installedDeps; marketplace plugins, binaries & credentials preserved$warnText)',
      );
      lastMessage = msg;
      lastError = ok ? null : warnText;
      status = ok ? SkillSyncStatus.success : SkillSyncStatus.error;
      progress = null;
      _notify();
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
      _notify();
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
    _notify();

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
      _notify();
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
      _notify();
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

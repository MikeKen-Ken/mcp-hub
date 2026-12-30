import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:webdav_client/webdav_client.dart' hide File;

import '../../common/app_locale.dart';
import '../../common/package_time.dart';
import '../../common/resilient_file_ops.dart';
import '../../common/sync_progress.dart';
import '../../common/writable_temp.dart';
import '../../services/mcp_paths.dart';
import '../../webdav/upload_size_warnings.dart';
import '../../webdav/package_sync_state_store.dart';
import '../../webdav/package_version_store.dart';
import '../../webdav/webdav_config.dart';
import '../../webdav/webdav_zip_paths.dart';
import '../../webdav/webdav_zip_transfer.dart';
import '../../webdav/zip_directory_codec.dart';
import '../../webdav/zip_package_meta.dart';
import '../skill_sync/skill_sync_result.dart';
import '../sync_status/sync_status.dart';
import 'antigravity_config_sync.dart';
import 'antigravity_diff_sync.dart';
import 'antigravity_plugin_deps.dart';
import 'antigravity_plugin_entry.dart';
import 'antigravity_plugin_pack_filter.dart';
import 'antigravity_process_detector.dart';

/// Cross-machine WebDAV sync and full-mirror local deployment for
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
    PackageSyncStateStore? syncStateStore,
    this.attemptStore,
    AntigravityPluginSelectionStore? selectionStore,
    AntigravityPluginDeps? depsInstaller,
    AntigravityProcessDetector? processDetector,
    bool? enableAutoApplyOnExit,
    @visibleForTesting this.deleteDirectoryFn,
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
       _syncStateStore = syncStateStore ?? PackageSyncStateStore(),
       _selectionStore = selectionStore ?? AntigravityPluginSelectionStore(),
       _depsInstaller = depsInstaller ?? const AntigravityPluginDeps(),
       _processDetector =
           processDetector ??
           (pluginsDirProvider != null
               ? AntigravityProcessDetector.neverRunning()
               : const AntigravityProcessDetector.desktopDefault()),
       _enableAutoApplyOnExit =
           enableAutoApplyOnExit ?? (pluginsDirProvider == null);

  final Future<WebDavConfig> Function() loadConfig;
  final String? Function() _pluginsDirProvider;
  final String? Function() _cacheDirProvider;
  final AntigravityConfigLayout? Function() _configLayoutProvider;
  final WebDavZipTransfer _zipTransfer;
  final ZipDirectoryCodec _zipCodec;
  final PackageVersionStore _versionStore;
  final PackageSyncStateStore _syncStateStore;
  final LastSyncAttemptStore? attemptStore;
  final AntigravityPluginSelectionStore _selectionStore;
  final AntigravityPluginDeps _depsInstaller;
  final AntigravityProcessDetector _processDetector;
  final bool _enableAutoApplyOnExit;
  final Future<void> Function(Directory dir)? deleteDirectoryFn;

  SkillSyncStatus status = SkillSyncStatus.idle;
  List<AntigravityPluginInfo> plugins = const [];
  List<String> cachedPluginNames = const [];
  bool hasLocalConfig = false;
  bool hasCachedConfig = false;
  bool isAntigravityRunning = false;
  List<AntigravityPendingItem> pendingColdItems = const [];
  List<String> lastFailureReasons = const [];
  DateTime? uploadedAt;
  SyncProgress? progress;
  String? lastMessage;
  String? lastError;
  bool _disposed = false;
  Timer? _exitWatchTimer;
  bool _exitPollInFlight = false;

  bool get hasPendingColdApply => pendingColdItems.isNotEmpty;

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _stopExitWatcher();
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

  Future<void> refreshLocalPlugins({bool notify = true}) async {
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
    if (notify) _notify();
  }

  Future<void> setPluginSelected(String dirName, bool selected) async {
    await _selectionStore.setSelected(dirName, selected);
    _notify();
  }

  Future<void> setAllPluginsSelected(bool selected) async {
    if (plugins.isEmpty) return;
    await _selectionStore.setAllSelected({
      for (final plugin in plugins) plugin.dirName: selected,
    });
    _notify();
  }

  /// Returns local plugin directories under [pluginsDir] that are absent from
  /// [cacheDir] and would be deleted by [applyFromCache].
  Future<List<({String dirName, String title, String path, bool isCold})>>
  previewExtraPluginsToDelete() async {
    final pDir = _pluginsDirProvider();
    final cDir = _cacheDirProvider();
    if (pDir == null || cDir == null) return const [];
    final cached = await AntigravityPluginInfo.scanDirectory(cDir);
    final cachedHasConfig = await Directory(
      p.join(cDir, AntigravityConfigSync.bundleDirName),
    ).exists();
    if (cached.isEmpty && !cachedHasConfig) return const [];
    final cachedDirNames = {for (final item in cached) item.dirName};
    final localByDir = {
      for (final item in await AntigravityPluginInfo.scanDirectory(pDir))
        item.dirName: item.title,
    };
    return AntigravityDiffSync.scanExtraPluginsAndCold(
      pluginsDir: pDir,
      cachedDirNames: cachedDirNames,
      titlesByDir: localByDir,
    );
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

  Future<SkillSyncResult> pushToWebDav({bool force = false}) => _run(
    activity: tr('上传', 'Upload'),
    action: (client, config) async {
      final timer = Stopwatch()..start();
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
        label: tr('正在扫描 Antigravity 插件与配置', 'Scanning Antigravity plugins & config'),
        current: 0,
        total: 2,
      );
      _notify();

      final entries = <ZipSourceEntry>[];
      for (final dirName in selected) {
        final pluginEntries = await _zipCodec.collectDirectoryEntries(
          sourceDir: p.join(pDir, dirName),
          skipDotEntries: false,
          useSyncPackFilter: true,
          shouldSkip: AntigravityPluginPackFilter.shouldSkipRelativePath,
        );
        for (final entry in pluginEntries) {
          entries.add(
            ZipSourceEntry(
              relativePath: '$dirName/${entry.relativePath}',
              filePath: entry.filePath,
              bytes: entry.bytes,
            ),
          );
        }
      }
      var configFiles = 0;
      if (configLayout != null && hasConfig) {
        final cfgEntries = await AntigravityConfigSync.collectBundleEntries(
          layout: configLayout,
        );
        configFiles = cfgEntries.length;
        entries.addAll(cfgEntries);
      }
      entries.sort((a, b) => a.relativePath.compareTo(b.relativePath));

      final localHash = await _zipCodec.computeEntriesHash(entries);
      final scope = PackageSyncStateStore.scopeFor(config);
      final remoteZip = WebDavZipPaths.antigravityPluginsZip(config);
      final saved = _syncStateStore.get(PackageVersionStore.antigravityPluginsKey);

      final scanMs = timer.elapsedMilliseconds;
      final reason = force
          ? tr('强制上传', 'forced')
          : saved == null || saved.configScope != scope
          ? tr('首次同步或目标变化', 'new target')
          : saved.lastUploadedHash != localHash
          ? tr('本地内容变化', 'local change')
          : saved.remoteFingerprint == null
          ? tr('缺少上次远端指纹', 'no previous remote fingerprint')
          : tr('远端变化或指纹不可用', 'remote change or missing fingerprint');

      if (!force &&
          saved != null &&
          saved.configScope == scope &&
          saved.lastUploadedHash == localHash &&
          saved.remoteFingerprint != null) {
        final remoteStat = await _safeReadRemoteStat(client, remoteZip);
        if (remoteStat?.fingerprint != null &&
            remoteStat!.fingerprint == saved.remoteFingerprint) {
          return SkillSyncResult(
            ok: true,
            pushedFiles: 0,
            packageCount: selected.length,
            recordAttempt: false,
            message: tr(
              'Antigravity 插件与配置无变动，已跳过上传（${selected.length} 个插件，${entries.length} 个文件）· ${timer.elapsedMilliseconds} ms',
              'Antigravity plugins & config unchanged; upload skipped (${selected.length} plugins, ${entries.length} files) · ${timer.elapsedMilliseconds} ms',
            ),
          );
        }
      }

      final packStart = timer.elapsedMilliseconds;
      final meta = ZipPackageMeta(uploadedAt: DateTime.now().toUtc());
      final packed = await _zipCodec.packEntriesToBytes(
        entries: entries,
        extraEntries: {ZipPackageMeta.entryName: meta.toUtf8Json()},
      );

      progress = SyncProgress(
        label: tr('正在上传插件与配置压缩包', 'Uploading plugin & config archive'),
        current: 1,
        total: 2,
      );
      _notify();

      final saveSize = await UploadSizeWarnings.prepare(config, remoteZip, packed.bytes);
      final packedMs = timer.elapsedMilliseconds;
      await _zipTransfer.uploadBytes(
        client: client,
        bytes: packed.bytes,
        remotePath: remoteZip,
      );
      final afterStat = await _safeReadRemoteStat(
        client,
        remoteZip,
        forceRefresh: true,
      );
      final networkMs = timer.elapsedMilliseconds - packedMs;
      await saveSize();
      await _syncStateStore.save(
        PackageVersionStore.antigravityPluginsKey,
        PackageSyncState(
          configScope: scope,
          lastUploadedHash: localHash,
          remoteFingerprint: afterStat?.fingerprint,
          localCacheHash: saved?.configScope == scope
              ? saved?.localCacheHash
              : null,
          cacheMatchesRemote: saved?.configScope == scope
              ? (saved?.cacheMatchesRemote ?? false)
              : false,
        ),
      );
      await _rememberUploadedAt(meta.uploadedAt);
      return SkillSyncResult(
        ok: true,
        pushedFiles: packed.fileCount,
        packageCount: selected.length,
        message: tr(
          '已上传 ${selected.length} 个 Antigravity 插件与配置（共 ${packed.fileCount} 个文件，含配置 $configFiles 个，已过滤二进制/node_modules/凭据）→ $remoteZip · $reason，扫描 $scanMs ms，打包 ${packedMs - packStart} ms，上传和查询远端信息 $networkMs ms（${packed.bytes.length} B）',
          'Uploaded ${selected.length} Antigravity plugins & config (${packed.fileCount} files, $configFiles config files; excluded binaries/node_modules/credentials) → $remoteZip · $reason, scan $scanMs ms, pack ${packedMs - packStart} ms, upload and stat $networkMs ms (${packed.bytes.length} B)',
        ),
      );
    },
  );

  Future<SkillSyncResult> pullFromWebDav({
    bool allowMissingRemote = false,
    bool force = false,
  }) =>
      _run(
        activity: tr('下载', 'Download'),
        action: (client, config) async {
          final cDir = _cacheDirProvider();
          if (cDir == null) {
            throw StateError(tr('当前平台不支持插件同步', 'Plugin sync unsupported on this platform'));
          }
          final remoteZip = WebDavZipPaths.antigravityPluginsZip(config);
          final scope = PackageSyncStateStore.scopeFor(config);
          final remoteStat = await _safeReadRemoteStat(client, remoteZip);
          final saved = _syncStateStore.get(
            PackageVersionStore.antigravityPluginsKey,
          );

          if (!force &&
              remoteStat?.fingerprint != null &&
              saved != null &&
              saved.configScope == scope &&
              saved.cacheMatchesRemote &&
              saved.remoteFingerprint == remoteStat!.fingerprint &&
              saved.localCacheHash != null &&
              await Directory(cDir).exists()) {
            final cacheEntries = await _zipCodec.collectDirectoryEntries(
              sourceDir: cDir,
              skipDotEntries: false,
              useSyncPackFilter: true,
            );
            final currentCacheHash = await _zipCodec.computeEntriesHash(
              cacheEntries,
            );
            if (currentCacheHash == saved.localCacheHash) {
              await refreshLocalPlugins();
              return SkillSyncResult(
                ok: true,
                pulledFiles: 0,
                packageCount: cachedPluginNames.length,
                recordAttempt: false,
                message: tr(
                  'Antigravity 插件与配置无变动，已跳过下载（缓存 ${cachedPluginNames.length} 个插件）',
                  'Antigravity plugins & config unchanged; download skipped (${cachedPluginNames.length} plugins cached)',
                ),
              );
            }
          }

          final remoteMod = remoteStat?.modifiedAt;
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

          final extracted = await _zipCodec.extractBytesWithMeta(
            zipBytes: bytes,
            targetDir: cDir,
            wipeTarget: true,
            skipDotEntries: false,
            computeDirHash: true,
            useSyncPackFilterForHash: true,
          );
          final cacheHash =
              extracted.dirHash ??
              await _zipCodec.computeEntriesHash(
                await _zipCodec.collectDirectoryEntries(
                  sourceDir: cDir,
                  skipDotEntries: false,
                  useSyncPackFilter: true,
                ),
              );
          await _syncStateStore.save(
            PackageVersionStore.antigravityPluginsKey,
            PackageSyncState(
              configScope: scope,
              lastUploadedHash: saved?.configScope == scope
                  ? saved?.lastUploadedHash
                  : null,
              remoteFingerprint: remoteStat?.fingerprint,
              localCacheHash: cacheHash,
              cacheMatchesRemote: true,
            ),
          );
          final stamp = extracted.meta?.uploadedAt ?? remoteMod;
          await _rememberUploadedAt(stamp);
          await refreshLocalPlugins();
          final cfgHint = hasCachedConfig
              ? tr('（含插件与全局配置）', ' (including config)')
              : '';
          return SkillSyncResult(
            ok: true,
            pulledFiles: extracted.fileCount,
            packageCount: cachedPluginNames.length,
            message: tr(
              '已下载 ${cachedPluginNames.length} 个 Antigravity 插件到缓存$cfgHint（${extracted.fileCount} 个文件${stamp == null ? '' : '，版本 ${formatPackageTime(stamp)}'}）',
              'Downloaded ${cachedPluginNames.length} Antigravity plugins to cache$cfgHint (${extracted.fileCount} files)',
            ),
          );
        },
      );

  Future<SkillSyncResult> mergeFromWebDav({
    bool allowMissingRemote = false,
    bool force = false,
  }) =>
      _run(
        activity: tr('合并', 'Merge'),
        action: (client, config) async {
          await refreshLocalPlugins();
          final pDir = _pluginsDirProvider();
          final cDir = _cacheDirProvider();
          if (pDir == null || cDir == null) {
            throw StateError(tr('当前平台不支持插件同步', 'Plugin sync unsupported on this platform'));
          }

          final cacheExistedBeforeSeed = await Directory(cDir).exists();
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
          final scope = PackageSyncStateStore.scopeFor(config);
          final remoteStat = await _safeReadRemoteStat(client, remoteZip);
          final saved = _syncStateStore.get(
            PackageVersionStore.antigravityPluginsKey,
          );

          if (!force &&
              cacheExistedBeforeSeed &&
              remoteStat?.fingerprint != null &&
              saved != null &&
              saved.configScope == scope &&
              saved.remoteFingerprint == remoteStat!.fingerprint) {
            await refreshLocalPlugins();
            return SkillSyncResult(
              ok: true,
              pulledFiles: 0,
              packageCount: cachedPluginNames.length,
              recordAttempt: false,
              message: tr(
                '远端 Antigravity 插件包无变动，已跳过下载（已保留本地缓存，当前 ${cachedPluginNames.length} 个插件）',
                'Remote Antigravity plugin archive unchanged; download skipped (${cachedPluginNames.length} plugins cached)',
              ),
            );
          }

          final remoteMod = remoteStat?.modifiedAt;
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

          final remoteStaging = await WritableTemp.createDir(
            'mcp_hub_ag_plugins_merge',
          );
          var files = 0;
          ZipPackageMeta? meta;
          try {
            final extracted = await _zipCodec.extractBytesWithMeta(
              zipBytes: bytes,
              targetDir: remoteStaging.path,
              wipeTarget: true,
              skipDotEntries: false,
            );
            files = extracted.fileCount;
            meta = extracted.meta;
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
          final cacheEntries = await _zipCodec.collectDirectoryEntries(
            sourceDir: cDir,
            skipDotEntries: false,
            useSyncPackFilter: true,
          );
          final cacheHash = await _zipCodec.computeEntriesHash(cacheEntries);
          await _syncStateStore.save(
            PackageVersionStore.antigravityPluginsKey,
            PackageSyncState(
              configScope: scope,
              lastUploadedHash: saved?.configScope == scope
                  ? saved?.lastUploadedHash
                  : null,
              remoteFingerprint: remoteStat?.fingerprint,
              localCacheHash: cacheHash,
              cacheMatchesRemote: false,
            ),
          );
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
  /// Antigravity config into `~/.gemini/` using byte-level incremental diff:
  /// - Zero-change plugins/config are skipped (no restart needed).
  /// - By default (`deferColdWhenRunning: false`), attempts direct incremental
  ///   writes for all changed plugins & config so 1-click sync succeeds when
  ///   files are unlocked; only failing/locked items fall back to
  ///   [pendingColdItems] with exact Win32 diagnostics.
  /// - Pass `deferColdWhenRunning: true` to conservatively defer cold items
  ///   (`sidecars/`, `mcp_config.json`, binaries, `config.json`, `plugin_data/`)
  ///   before attempting writes while Antigravity is running.
  Future<SkillSyncResult> applyFromCache({
    bool autoInstallDeps = true,
    bool skipIfCacheEmpty = false,
    bool deferColdWhenRunning = false,
  }) async {
    if (status == SkillSyncStatus.syncing) {
      return SkillSyncResult(
        ok: false,
        message: tr('已有插件同步任务进行中，请稍候', 'Plugin sync is already in progress'),
      );
    }
    status = SkillSyncStatus.syncing;
    lastError = null;
    lastFailureReasons = const [];
    progress = SyncProgress(
      label: tr('正在比对 Antigravity 插件与配置差异', 'Diffing Antigravity plugins & config'),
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
        pendingColdItems = const [];
        _stopExitWatcher();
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

      final pluginPlans = <({
        AntigravityPluginInfo info,
        String targetDir,
        FileDiffPlan diff,
        bool needsDeps,
        bool isCold,
      })>[];

      var unchangedPlugins = 0;
      for (final item in cached) {
        final targetPluginDir = p.join(pDir, item.dirName);
        final computed =
            await AntigravityDiffSync.computePluginDirectoryDiffAndCold(
              sourceDir: item.path,
              targetDir: targetPluginDir,
              useSyncIgnore: true,
            );
        final diff = computed.diff;
        final needsDeps =
            autoInstallDeps && await _needsNpmInstall(item.path, targetPluginDir);
        if (!diff.hasChanges && !needsDeps) {
          unchangedPlugins += 1;
          continue;
        }
        pluginPlans.add((
          info: item,
          targetDir: targetPluginDir,
          diff: diff,
          needsDeps: needsDeps,
          isCold: computed.isCold,
        ));
      }

      final cachedDirNames = {for (final item in cached) item.dirName};
      final localByDir = {
        for (final item in await AntigravityPluginInfo.scanDirectory(pDir))
          item.dirName: item.title,
      };
      final extraPluginsToDelete =
          await AntigravityDiffSync.scanExtraPluginsAndCold(
            pluginsDir: pDir,
            cachedDirNames: cachedDirNames,
            titlesByDir: localByDir,
          );

      final configLayout = _configLayoutProvider();
      final configDiff = (cachedHasConfig && configLayout != null)
          ? await AntigravityConfigSync.inspectLocalDiff(
              sourceConfigBundleDir: cachedConfigDir,
              layout: configLayout,
            )
          : AntigravityConfigDiffSummary.empty;

      if (pluginPlans.isEmpty &&
          extraPluginsToDelete.isEmpty &&
          !configDiff.hasChanges) {
        isAntigravityRunning = (await _processDetector.detect()).isRunning;
        pendingColdItems = const [];
        lastFailureReasons = const [];
        _stopExitWatcher();
        await refreshLocalPlugins();
        final msg = tr(
          'Antigravity 插件与配置均已是最新（已跳过 ${cached.length} 个无变动插件，无需重启）',
          'Antigravity plugins & config are already up to date (skipped ${cached.length} unchanged plugins; no restart needed)',
        );
        lastMessage = msg;
        status = SkillSyncStatus.success;
        progress = null;
        _notify();
        return SkillSyncResult(
          ok: true,
          packageCount: cached.length,
          message: msg,
        );
      }

      progress = SyncProgress(
        label: tr('正在应用 Antigravity 插件与配置', 'Applying Antigravity plugins & config'),
      );
      _notify();

      final runtime = await _processDetector.detect();
      isAntigravityRunning = runtime.isRunning;

      var totalFiles = 0;
      var appliedPlugins = 0;
      var deletedPlugins = 0;
      var installedDeps = 0;
      var wroteColdWhileRunning = false;
      final failureReasons = <String>[];
      final nextPending = <AntigravityPendingItem>[];

      for (final extra in extraPluginsToDelete) {
        if (extra.isCold && runtime.isRunning && deferColdWhenRunning) {
          nextPending.add(
            AntigravityPendingItem(
              id: 'delete:${extra.dirName}',
              label: '${extra.title} (${extra.dirName})',
              reason: tr(
                '待清理的本地多余插件含常驻 Sidecar / MCP 进程或二进制，运行中删除可能触发文件锁',
                'Extra local plugin to remove uses persistent Sidecar/MCP process or binaries; deleting while running risks locks',
              ),
              changeCount: 1,
            ),
          );
          continue;
        }
        try {
          final dir = Directory(extra.path);
          if (await dir.exists()) {
            final delImpl =
                deleteDirectoryFn ??
                ((Directory d) => ResilientFileOps.deleteEntityResilient(
                  d,
                  delaysMs: ResilientFileOps.fastLockRetryDelaysMs,
                ));
            await delImpl(dir);
          }
          deletedPlugins += 1;
          totalFiles += 1;
          if (extra.isCold && runtime.isRunning) {
            wroteColdWhileRunning = true;
          }
        } catch (error) {
          final reason = AntigravityDiffSync.describeApplyError(
            error,
            itemLabel: extra.dirName,
            relativePath: '',
            antigravityRunning: runtime.isRunning,
          );
          failureReasons.add(reason);
          nextPending.add(
            AntigravityPendingItem(
              id: 'delete:${extra.dirName}',
              label: '${extra.title} (${extra.dirName})',
              reason: reason,
              changeCount: 1,
            ),
          );
        }
      }

      for (final entry in pluginPlans) {
        if (entry.isCold && runtime.isRunning && deferColdWhenRunning) {
          nextPending.add(
            AntigravityPendingItem(
              id: entry.info.dirName,
              label: '${entry.info.title} (${entry.info.dirName})',
              reason: tr(
                '含常驻 Sidecar / MCP 进程或二进制（${entry.diff.changeCount} 个文件待更新），运行中覆盖会触发文件锁或代码不同步',
                'Uses persistent Sidecar/MCP process or native binaries (${entry.diff.changeCount} file changes); writing while running risks locks or stale code',
              ),
              changeCount: entry.diff.changeCount,
            ),
          );
          continue;
        }

        final report = await AntigravityDiffSync.applyDirectoryDiff(
          sourceDir: entry.info.path,
          targetDir: entry.targetDir,
          plan: entry.diff,
          itemLabel: entry.info.dirName,
          antigravityRunning: runtime.isRunning,
        );
        totalFiles += report.appliedFiles;
        var itemFailed = !report.ok;
        if (!report.ok) {
          failureReasons.addAll(report.failures);
        }

        if (!itemFailed && entry.needsDeps) {
          final depRes = await _depsInstaller.ensureDependenciesInstalled(
            entry.targetDir,
          );
          if (depRes.ran) {
            if (depRes.ok) {
              installedDeps += 1;
            } else if (depRes.message.isNotEmpty) {
              itemFailed = true;
              failureReasons.add(depRes.message);
            }
          }
        }

        if (itemFailed) {
          nextPending.add(
            AntigravityPendingItem(
              id: entry.info.dirName,
              label: '${entry.info.title} (${entry.info.dirName})',
              reason: report.failures.isNotEmpty
                  ? report.failures.first
                  : failureReasons.last,
              changeCount: entry.diff.changeCount,
            ),
          );
        } else {
          appliedPlugins += 1;
          if (entry.isCold && runtime.isRunning) {
            wroteColdWhileRunning = true;
          }
        }
      }

      var appliedConfigFiles = 0;
      if (configDiff.hasChanges && configLayout != null) {
        if (runtime.isRunning && deferColdWhenRunning) {
          if (configDiff.configJsonChanged) {
            nextPending.add(
              AntigravityPendingItem(
                id: 'config.json',
                label: 'config.json',
                reason: tr(
                  'Antigravity 运行中，language_server 内存态会回写覆盖 config.json',
                  'language_server holds config.json in memory and overwrites external edits while running',
                ),
                changeCount: 1,
              ),
            );
          }
          if (configDiff.sidecarsDiff.hasChanges) {
            nextPending.add(
              AntigravityPendingItem(
                id: 'sidecars',
                label: 'sidecars/',
                reason: tr(
                  '含 ${configDiff.sidecarsDiff.changeCount} 个 Sidecar 进程文件待同步',
                  '${configDiff.sidecarsDiff.changeCount} Sidecar file changes awaiting sync',
                ),
                changeCount: configDiff.sidecarsDiff.changeCount,
              ),
            );
          }
          if (configDiff.pluginDataDiff.hasChanges) {
            nextPending.add(
              AntigravityPendingItem(
                id: 'plugin_data',
                label: 'plugin_data/',
                reason: tr(
                  '含 ${configDiff.pluginDataDiff.changeCount} 个运行中插件数据文件待同步',
                  '${configDiff.pluginDataDiff.changeCount} active plugin_data changes awaiting sync',
                ),
                changeCount: configDiff.pluginDataDiff.changeCount,
              ),
            );
          }
        } else {
          final cfgReport = await AntigravityConfigSync.applyDiffToLocal(
            sourceConfigBundleDir: cachedConfigDir,
            layout: configLayout,
            diff: configDiff,
            antigravityRunning: runtime.isRunning,
          );
          appliedConfigFiles = cfgReport.appliedFiles;
          totalFiles += appliedConfigFiles;
          if (!cfgReport.ok) {
            failureReasons.addAll(cfgReport.failures);
            nextPending.add(
              AntigravityPendingItem(
                id: 'antigravity-config',
                label: tr('Antigravity 配置/数据', 'Antigravity config/data'),
                reason: cfgReport.failures.first,
                changeCount:
                    (configDiff.configJsonChanged ? 1 : 0) +
                    configDiff.sidecarsDiff.changeCount +
                    configDiff.pluginDataDiff.changeCount,
              ),
            );
          } else if (runtime.isRunning) {
            wroteColdWhileRunning = true;
          }
        }
      }

      pendingColdItems = nextPending;
      lastFailureReasons = failureReasons;
      if (pendingColdItems.isNotEmpty && runtime.isRunning) {
        _startExitWatcherIfEnabled();
      } else {
        _stopExitWatcher();
      }

      await refreshLocalPlugins();

      final ok = failureReasons.isEmpty;
      final parts = <String>[];
      if (appliedPlugins > 0 || appliedConfigFiles > 0) {
        final cfgHint = appliedConfigFiles > 0
            ? tr('（含配置 $appliedConfigFiles 个）', ' (incl. $appliedConfigFiles config files)')
            : '';
        final depsHint = installedDeps > 0
            ? tr('，安装依赖 $installedDeps 个', ', installed deps for $installedDeps')
            : '';
        parts.add(
          tr(
            '已增量应用 $appliedPlugins 个插件 / $totalFiles 个文件$cfgHint$depsHint',
            'Incrementally applied $appliedPlugins plugins / $totalFiles files$cfgHint$depsHint',
          ),
        );
      }
      if (deletedPlugins > 0) {
        parts.add(
          tr(
            '清理多余插件 $deletedPlugins 个',
            'removed $deletedPlugins extra plugin(s)',
          ),
        );
      }
      if (unchangedPlugins > 0) {
        parts.add(
          tr('跳过 $unchangedPlugins 个无变动插件', 'skipped $unchangedPlugins unchanged'),
        );
      }
      if (pendingColdItems.isNotEmpty && ok) {
        parts.add(
          tr(
            '以下 ${pendingColdItems.length} 项因 Antigravity 运行中已暂缓（关闭后自动应用或点「平滑重启并应用」）',
            '${pendingColdItems.length} cold item(s) deferred while Antigravity is running (auto-applies on exit or click Restart & Apply)',
          ),
        );
      } else if (ok && pendingColdItems.isEmpty && wroteColdWhileRunning) {
        parts.add(
          tr(
            '检测到 Antigravity 运行中：已直接写入，如个别 Sidecar / 配置未立即生效可重启 Antigravity',
            'Antigravity is running: written directly; restart Antigravity if Sidecar/config changes do not take effect immediately',
          ),
        );
      }
      if (!ok) {
        parts.add(
          tr(
            '失败原因（${failureReasons.length} 项）：${failureReasons.join('；')}',
            'Failure reasons (${failureReasons.length}): ${failureReasons.join('; ')}',
          ),
        );
      }

      final msg = parts.isEmpty
          ? tr('已应用 Antigravity 插件与配置', 'Applied Antigravity plugins & config')
          : parts.join('；');
      lastMessage = msg;
      lastError = ok ? null : failureReasons.join('\n');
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
      lastFailureReasons = [lastError!];
      status = SkillSyncStatus.error;
      progress = null;
      _notify();
      return SkillSyncResult(ok: false, message: lastError!);
    }
  }

  /// Gracefully closes Antigravity (if running), applies all pending updates,
  /// and relaunches Antigravity automatically.
  Future<SkillSyncResult> restartAntigravityAndApply({
    bool autoInstallDeps = true,
  }) async {
    if (status == SkillSyncStatus.syncing) {
      return SkillSyncResult(
        ok: false,
        message: tr('已有插件同步任务进行中，请稍候', 'Plugin sync is already in progress'),
      );
    }

    _stopExitWatcher();
    SkillSyncResult? innerResult;
    final restartRes = await _processDetector.restartAround(() async {
      innerResult = await applyFromCache(
        autoInstallDeps: autoInstallDeps,
        deferColdWhenRunning: false,
      );
      return (ok: innerResult!.ok, message: innerResult!.message);
    });

    final runtime = await _processDetector.detect();
    isAntigravityRunning = runtime.isRunning;

    if (innerResult == null) {
      lastError = restartRes.message;
      lastMessage = restartRes.message;
      lastFailureReasons = [restartRes.message];
      status = SkillSyncStatus.error;
      _notify();
      return SkillSyncResult(ok: false, message: restartRes.message);
    }

    lastMessage = restartRes.message;
    lastError = restartRes.ok ? null : (lastError ?? restartRes.message);
    status = restartRes.ok ? SkillSyncStatus.success : SkillSyncStatus.error;
    _notify();
    return SkillSyncResult(
      ok: restartRes.ok,
      deployedFiles: innerResult!.deployedFiles,
      packageCount: innerResult!.packageCount,
      message: restartRes.message,
    );
  }

  Future<bool> _needsNpmInstall(String sourceDir, String targetDir) async {
    final srcPkg = File(p.join(sourceDir, 'package.json'));
    final dstPkg = File(p.join(targetDir, 'package.json'));
    final hasPkg = await srcPkg.exists() || await dstPkg.exists();
    if (!hasPkg) return false;
    return !await Directory(p.join(targetDir, 'node_modules')).exists();
  }

  void _startExitWatcherIfEnabled() {
    if (!_enableAutoApplyOnExit || _disposed) return;
    if (_exitWatchTimer != null && _exitWatchTimer!.isActive) return;
    _exitWatchTimer = Timer(const Duration(seconds: 3), () {
      unawaited(_pollAntigravityExit());
    });
  }

  Future<void> _pollAntigravityExit() async {
    if (_disposed || _exitPollInFlight || !hasPendingColdApply) {
      if (!hasPendingColdApply) _stopExitWatcher();
      return;
    }
    if (status == SkillSyncStatus.syncing) {
      _startExitWatcherIfEnabled();
      return;
    }
    _exitPollInFlight = true;
    var exited = false;
    try {
      final runtime = await _processDetector.detect();
      isAntigravityRunning = runtime.isRunning;
      if (!runtime.isRunning) {
        exited = true;
        _stopExitWatcher();
        await applyFromCache(deferColdWhenRunning: false);
      }
    } finally {
      _exitPollInFlight = false;
      if (!exited && !_disposed && hasPendingColdApply) {
        _startExitWatcherIfEnabled();
      }
    }
  }

  void _stopExitWatcher() {
    _exitWatchTimer?.cancel();
    _exitWatchTimer = null;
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
    progress = SyncProgress(
      label: tr('$activity Antigravity 插件', '$activity Antigravity plugins'),
    );
    _notify();

    final warnings = UploadSizeWarnings();
    try {
      final config = await loadConfig();
      if (!config.enabled || !config.isConfigured) {
        throw StateError(tr('请先配置并启用 WebDAV', 'Configure and enable WebDAV first'));
      }
      final client = _zipTransfer.clientFor(config);
      if (client == null) {
        throw StateError(tr('WebDAV 未配置完整', 'WebDAV is not fully configured'));
      }
      final raw = await warnings.run(() => action(client, config));
      final result = warnings.isEmpty ? raw : raw.withMessage(warnings.prependTo(raw.message));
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
      lastError = warnings.prependTo('$error');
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

  Future<RemoteFileStat?> _safeReadRemoteStat(
    Client client,
    String remotePath, {
    bool forceRefresh = false,
  }) async {
    try {
      return await _zipTransfer.readRemoteStat(
        client: client,
        remotePath: remotePath,
        forceRefresh: forceRefresh,
      );
    } catch (_) {
      return null;
    }
  }

  Future<void> _rememberUploadedAt(DateTime? time) async {
    if (time == null) return;
    uploadedAt = time;
    await _versionStore.save(PackageVersionStore.antigravityPluginsKey, time);
  }

  Future<void> _safeDeleteDir(Directory dir) async {
    try {
      await ResilientFileOps.deleteEntityResilient(
        dir,
        delaysMs: ResilientFileOps.fastLockRetryDelaysMs,
      );
    } catch (_) {}
  }
}

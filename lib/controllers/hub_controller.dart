import 'dart:async';
import 'dart:collection';

import 'package:flutter/foundation.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import '../common/agent_platforms.dart';
import '../common/app_locale.dart';
import '../common/package_time.dart';
import '../app_brand.dart';
import '../features/antigravity_plugins/antigravity_plugins.dart';
import '../features/change_diff/change_diff.dart';
import '../features/config_backup/config_backup.dart';
import '../features/hub_configuration/hub_configuration.dart';
import '../features/operation_logs/operation_logs.dart';
import '../features/skill_sync/skill_sync.dart';
import '../features/sync_status/sync_status.dart';
import 'hub_maintenance_actions.dart';
import 'hub_portable_sync_coordinator.dart';
import '../models/mcp_server_entry.dart';
import '../models/mcp_transport.dart';
import '../services/hub_mcp_constants.dart';
import '../services/hub_mcp_host.dart';
import '../services/mcp_catalog_store.dart';
import '../services/mcp_client_configurator.dart';
import '../services/mcp_paths.dart';
import '../services/mcp_process_manager.dart';
import '../services/mcp_repo_post_pull.dart';
import '../services/mcp_repo_service.dart';
import '../models/mcp_server_runtime_info.dart';
import '../services/mcp_server_runtime_resolver.dart';
import '../services/platform_formats_exporter.dart';
import '../services/repo_name.dart';
import '../webdav/upload_size_warnings.dart';
import '../webdav/catalog_sync_base_store.dart';
import '../webdav/catalog_sync_document.dart';
import '../webdav/catalog_sync_mapper.dart';
import '../webdav/package_sync_state_store.dart';
import '../webdav/package_version_store.dart';
import '../webdav/webdav_config.dart';
import '../webdav/webdav_sync_service.dart';
import '../webdav/webdav_zip_transfer.dart';

/// FIFO 异步互斥锁，支持同一 Zone 内重入，避免嵌套调用死锁。
class _AsyncFifoMutex {
  final Queue<Completer<void>> _waiters = Queue<Completer<void>>();
  bool _locked = false;

  Future<T> run<T>(Future<T> Function() action) async {
    if (Zone.current[this] == true) {
      return action();
    }
    if (_locked) {
      final waiter = Completer<void>();
      _waiters.add(waiter);
      await waiter.future;
    } else {
      _locked = true;
    }
    try {
      return await runZoned(action, zoneValues: {this: true});
    } finally {
      if (_waiters.isNotEmpty) {
        _waiters.removeFirst().complete();
      } else {
        _locked = false;
      }
    }
  }
}

/// App-wide Hub state: catalog, toggles, clone, process, client config, WebDAV.
class HubController extends ChangeNotifier {
  HubController({
    McpCatalogStore? catalogStore,
    McpRepoService? repoService,
    McpProcessManager? processManager,
    WebDavConfigStore? webDavConfigStore,
    OperationLogStore? operationLogStore,
    AntigravityPluginSyncService? antigravityPluginSync,
    WebDavZipTransfer? zipTransfer,
    CatalogSyncBaseStore? syncBaseStore,
    ChangeDiffService? changeDiffService,
    bool initiallyLoading = true,
  }) : _catalogStore = catalogStore ?? McpCatalogStore(),
       _repoService = repoService ?? McpRepoService(),
       _processManager =
           processManager ?? McpProcessManager(onStateChanged: () {}),
       _webDavConfigStore = webDavConfigStore ?? WebDavConfigStore(),
       _ownsOperationLogs = operationLogStore == null,
       _loading = initiallyLoading {
    if (processManager == null) {
      _processManager.onStateChanged = _onProcessStateChanged;
    }
    operationLogs = operationLogStore ?? OperationLogStore();
    _logRecorder = OperationLogRecorder(operationLogs);
    hubMcpHost = HubMcpHost(this);
    hubMcpHost.addListener(_onHostChanged);
    _packageVersions = PackageVersionStore();
    _packageSyncStates = PackageSyncStateStore();
    _zipTransfer = zipTransfer ?? WebDavZipTransfer();
    syncAttempts = LastSyncAttemptStore();
    webDavSync = WebDavSyncService(
      loadConfig: () async => webDavConfig,
      loadLocalDocument: () async => CatalogSyncMapper.toDocument(_servers),
      applyDocument: _applySyncDocument,
      baseStore: syncBaseStore,
      zipTransfer: _zipTransfer,
      versionStore: _packageVersions,
      syncStateStore: _packageSyncStates,
      attemptStore: syncAttempts,
      isExternalSyncBusy: () =>
          hubConfiguration.busy ||
          skillSync.status == SkillSyncStatus.syncing ||
          antigravityPlugins.status == SkillSyncStatus.syncing,
      readCatalogVersion: () => _catalogMutationVersion,
      runWithCatalogLock: _withCatalogLock,
      onAutoSyncLogged:
          ({
            required action,
            required ok,
            required message,
            required dataChanged,
            duration,
            error,
          }) {
            if (!ok || dataChanged) {
              unawaited(
                _logRecorder.recordWebDavCatalog(
                  action: action,
                  ok: ok,
                  message: message,
                  durationMs: duration?.inMilliseconds,
                  trigger: OperationLogTrigger.auto,
                ),
              );
            }
          },
    );
    skillSync = SkillSyncService(
      loadConfig: () async => webDavConfig,
      folderSync: SkillWebDavFolderSync(
        zipTransfer: _zipTransfer,
        syncStateStore: _packageSyncStates,
      ),
      versionStore: _packageVersions,
      syncStateStore: _packageSyncStates,
      attemptStore: syncAttempts,
    );
    skillSync.addListener(_onSkillSyncChanged);
    antigravityPlugins =
        antigravityPluginSync ??
        AntigravityPluginSyncService(
          loadConfig: () async => webDavConfig,
          zipTransfer: _zipTransfer,
          versionStore: _packageVersions,
          syncStateStore: _packageSyncStates,
          attemptStore: syncAttempts,
        );
    hubConfiguration = HubConfigurationSession(
      webDav: webDavSync,
      skillSync: skillSync,
      antigravityPlugins: antigravityPlugins,
      portable: (upload, base) => HubPortableSyncCoordinator(
        syncStates: _packageSyncStates,
        zipTransfer: _zipTransfer,
        autoConfigBackup: autoConfigBackup,
        antigravityPlugins: antigravityPlugins,
        getWebDavConfig: () => webDavConfig,
        getServers: () => _servers,
        setServers: _setServers,
        saveCatalog: _catalogStore.save,
        repairWorkingDirectories: _repairInvalidWorkingDirectories,
        refreshGitManagedFlags: _refreshGitManagedFlags,
        refreshClientStatus: refreshClientStatus,
        autoStartEnabledServers: autoStartEnabledServers,
        consumeDeferredAutoStart: () {
          final value = _deferredAutoStartAfterDownload;
          _deferredAutoStartAfterDownload = false;
          return value;
        },
        isDisposed: () => _disposed,
        isShuttingDown: () => _shuttingDown,
        notify: _notify,
      ).run(upload, base),
      ensureReady: _ensureWebDavReadyForManualSync,
      currentMessage: () => _lastMessage,
      setMessage: (message) => _lastMessage = message,
      logRecorder: _logRecorder,
      prefetchRemoteIndex: () => _zipTransfer.prefetchRemoteRoot(webDavConfig),
      onUploadSucceeded: () => changeDiff.captureSyncBaseline(),
      onDownloadOrMergeCompleted: () async =>
          changeDiff.scheduleUncommittedBadgeRefresh(),
    );
    _maintenance = HubMaintenanceActions(
      antigravityPlugins: antigravityPlugins,
      logRecorder: _logRecorder,
      setMessage: (message) => _lastMessage = message,
      notify: _notify,
      refreshCounts: () => refreshCursorItemCounts(),
      onAfterSync: () => changeDiff.scheduleUncommittedBadgeRefresh(),
    );
    configBackup = ConfigBackupService();
    autoConfigBackup = AutoConfigBackupService(
      backupService: configBackup,
      loadServers: () async => List<McpServerEntry>.from(_servers),
      isWriteBusy: () => isSyncBusy,
      onAutoBackupLogged: (result, duration) {
        unawaited(
          _logRecorder.recordBackup(
            action: tr('定时自动备份', 'Scheduled auto backup'),
            target: result.path,
            trigger: OperationLogTrigger.auto,
            result: result,
            durationMs: duration.inMilliseconds,
          ),
        );
      },
    );
    changeDiff =
        changeDiffService ??
        ChangeDiffService(
          loadServers: () async => List<McpServerEntry>.from(_servers),
          backupService: configBackup,
          backupDirectoryProvider: () => autoConfigBackup.effectiveDirectory,
        );
  }

  final McpCatalogStore _catalogStore;
  final McpRepoService _repoService;
  final McpProcessManager _processManager;
  final WebDavConfigStore _webDavConfigStore;
  final bool _ownsOperationLogs;
  final _uuid = const Uuid();

  bool _lastSetEnabledOk = true;
  bool get lastSetEnabledOk => _lastSetEnabledOk;
  bool _lastUpdateAllOk = true;
  bool get lastUpdateAllOk => _lastUpdateAllOk;
  bool _deferredAutoStartAfterDownload = false;

  late final OperationLogStore operationLogs;
  late final OperationLogRecorder _logRecorder;
  late final HubMcpHost hubMcpHost;
  late final PackageVersionStore _packageVersions;
  late final PackageSyncStateStore _packageSyncStates;
  late final WebDavZipTransfer _zipTransfer;
  late final LastSyncAttemptStore syncAttempts;
  late final WebDavSyncService webDavSync;
  late final SkillSyncService skillSync;
  late final AntigravityPluginSyncService antigravityPlugins;
  late final HubConfigurationSession hubConfiguration;
  late final HubMaintenanceActions _maintenance;
  late final ConfigBackupService configBackup;
  late final AutoConfigBackupService autoConfigBackup;
  late final ChangeDiffService changeDiff;
  CursorItemCounts cursorItemCounts = CursorItemCounts.empty;
  final _cursorItemCounter = const CursorItemCounter();
  SkillSyncStatus _skillSyncStatus = SkillSyncStatus.idle;

  final _catalogMutex = _AsyncFifoMutex();
  int _catalogMutationVersion = 0;
  final Set<String> _addingServerIds = {};

  List<McpServerEntry> _servers = [];
  WebDavConfig webDavConfig = WebDavConfig.empty;
  bool _loading;
  bool _disposed = false;
  bool _shuttingDown = false;
  String? _lastMessage;
  final Map<AgentPlatformId, McpClientAlignReport?> _clientAlignReports = {};
  final Map<String, bool> _gitManaged = {};

  @visibleForTesting
  int get catalogMutationVersion => _catalogMutationVersion;

  Future<T> _withCatalogLock<T>(Future<T> Function() action) =>
      _catalogMutex.run(action);

  void _setServers(List<McpServerEntry> next) {
    _servers = next;
    _catalogMutationVersion++;
  }

  Map<String, Map<String, String>> get _hubClientExtraHeaders {
    final token = hubMcpHost.authToken;
    if (token == null || token.isEmpty) return const {};
    return {
      HubMcpConstants.serverKey: {'Authorization': 'Bearer $token'},
    };
  }

  List<McpServerEntry> get servers => List.unmodifiable(_servers);
  McpServerEntry? serverById(String id) {
    final index = _servers.indexWhere((server) => server.id == id);
    return index < 0 ? null : _servers[index];
  }

  bool get loading => _loading;
  String? get lastMessage => _lastMessage;
  int get uncommittedChangeCount => changeDiff.uncommittedChangeCount;

  McpClientAlignReport? clientAlignReport(AgentPlatformId platform) =>
      _clientAlignReports[platform];

  /// 兼容旧 UI。
  McpClientAlignReport? get cursorAlignReport =>
      _clientAlignReports[AgentPlatformId.cursor];

  /// 兼容旧 UI。
  McpClientAlignReport? get codexAlignReport =>
      _clientAlignReports[AgentPlatformId.codex];

  McpClientAlignReport? get openCodeAlignReport =>
      _clientAlignReports[AgentPlatformId.openCode];

  Iterable<McpClientAlignReport?> get mcpClientAlignReports =>
      AgentPlatforms.mcpConfigurable.map((p) => _clientAlignReports[p.id]);

  /// `null` 表示检测中；兼容旧 UI。
  bool? get cursorConfigured =>
      _clientAlignReports[AgentPlatformId.cursor]?.isAligned;

  /// `null` 表示检测中；兼容旧 UI。
  bool? get codexConfigured =>
      _clientAlignReports[AgentPlatformId.codex]?.isAligned;
  bool get isDesktopSupported => McpPaths.isDesktopSupported;

  String get hubEndpointUrl => hubMcpHost.endpointUrl;

  McpProcessState processState(String id) => _processManager.stateFor(id);

  bool isGitManaged(String id) => _gitManaged[id] ?? false;

  bool isNeedsClone(McpServerEntry server) {
    if (server.builtIn) return false;
    final repo = server.repoUrl?.trim();
    return repo != null && repo.isNotEmpty && !isGitManaged(server.id);
  }

  List<String> processOutputFor(String id) => _processManager.outputLinesFor(id);

  McpServerRuntimeInfo runtimeInfoFor(McpServerEntry server) {
    return McpServerRuntimeResolver.resolve(
      server: server,
      hubHost: hubMcpHost,
      processState: processState(server.id),
      gitManaged: isGitManaged(server.id),
    );
  }

  bool get hasUpdatableServers => _servers.any((s) => isGitManaged(s.id));

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  void _onProcessStateChanged() => _notify();

  void _onHostChanged() {
    if (_disposed) return;
    _syncBuiltInUrl();
    _notify();
  }

  void _onSkillSyncChanged() {
    if (_disposed) return;
    final status = skillSync.status;
    final finished =
        _skillSyncStatus == SkillSyncStatus.syncing &&
        status != SkillSyncStatus.syncing;
    _skillSyncStatus = status;
    if (finished) unawaited(refreshCursorItemCounts());
  }

  Future<void> load() async {
    _loading = true;
    notifyListeners();
    try {
      final loaded = await Future.wait<dynamic>([
        operationLogs.load(),
        _webDavConfigStore.load(),
        _catalogStore.load(),
        _packageVersions.load(),
        _packageSyncStates.load(),
        syncAttempts.load(),
        webDavSync.loadPendingTombstones(),
        antigravityPlugins.initialize(),
      ]);
      webDavConfig = loaded[1] as WebDavConfig;
      webDavSync.hydrateCatalogUploadedAt(
        _packageVersions.get(PackageVersionStore.catalogKey),
      );
      skillSync.hydratePackageUploadedAt(_packageVersions.snapshot());
      antigravityPlugins.hydrateUploadedAt(
        _packageVersions.get(PackageVersionStore.antigravityPluginsKey),
      );
      await webDavSync.seedCatalogUploadedAtIfMissing();
      await _withCatalogLock(() async {
        _setServers(loaded[2] as List<McpServerEntry>);
        await _ensureBuiltInHubMcp();
        await _repairInvalidWorkingDirectories();
        await _migrateAutoStartForEnabledServers();
        await _refreshGitManagedFlags();
      });
      _loading = false;
      _notify();
      if (_disposed || _shuttingDown) return;

      final clientAndHostTask = () async {
        await _syncHubMcpHost();
        if (_disposed || _shuttingDown) return;
        await refreshClientStatus();
        if (_disposed || _shuttingDown) return;
        await _refreshConfiguredClientsForHubTokenRotation();
      }();

      unawaited(_exportPlatformFormats());
      changeDiff.scheduleUncommittedBadgeRefresh();
      if (webDavConfig.enabled &&
          webDavConfig.autoPull &&
          webDavConfig.isConfigured) {
        unawaited(webDavSync.mergeNow(automatic: true));
      }

      await Future.wait([
        clientAndHostTask,
        autoStartEnabledServers(),
        autoConfigBackup.initialize(),
        webDavSync.startPolling(),
      ]);
    } catch (error) {
      _lastMessage = tr(
        '启动加载失败：$error',
        'Startup load failed: $error',
      );
      debugPrint('HubController.load failed: $error');
    } finally {
      if (_loading && !_disposed) {
        _loading = false;
        notifyListeners();
      }
    }
  }

  /// 旧目录里「已启用但 autoStart=false」会导致不启动；迁移为一致标记。
  Future<void> _migrateAutoStartForEnabledServers() async {
    await _withCatalogLock(() async {
      var changed = false;
      final next = <McpServerEntry>[];
      for (final server in _servers) {
        if (server.shouldAutoStartByHub && !server.autoStart) {
          changed = true;
          next.add(server.copyWith(autoStart: true));
        } else {
          next.add(server);
        }
      }
      if (!changed) return;
      _setServers(next);
      await _persist(scheduleRemote: false);
    });
  }

  Future<void> _refreshGitManagedFlags() async {
    final results = await Future.wait([
      for (final server in _servers)
        _repoService
            .isHubGitCheckout(server.localPath)
            .then((managed) => MapEntry(server.id, managed)),
    ]);
    _gitManaged
      ..clear()
      ..addEntries(results);
  }

  /// 客户端会直接使用目录中的 cwd；失效目录会令 Windows 无法创建 stdio
  /// 进程。优先回退到已存在的本地仓库，否则清空 cwd 让客户端继承自身目录。
  Future<bool> _repairInvalidWorkingDirectories({bool persist = true}) async {
    return _withCatalogLock(() async {
      var changed = false;
      final next = <McpServerEntry>[];
      for (final server in _servers) {
        final configured = server.cwd;
        if (configured == null || configured.trim().isEmpty) {
          next.add(server);
          continue;
        }
        final resolved = await _processManager.resolveWorkingDirectory(server);
        if (resolved == configured) {
          next.add(server);
          continue;
        }
        changed = true;
        next.add(
          resolved == null
              ? server.copyWith(clearCwd: true)
              : server.copyWith(cwd: resolved),
        );
      }
      if (!changed) return false;
      _setServers(next);
      if (persist) {
        await _persist(scheduleRemote: false);
      }
      return true;
    });
  }

  Future<void> _applySyncDocument(CatalogSyncDocument doc) async {
    final outcome = await _withCatalogLock(() async {
      final prevExec = {
        for (final s in _servers)
          s.id: (
            transport: s.transport,
            command: s.command,
            args: List<String>.from(s.args),
            url: s.url,
            enabled: s.enabled,
          ),
      };
      _setServers(CatalogSyncMapper.applyDocument(local: _servers, doc: doc));
      await _ensureBuiltInHubMcp(persist: false);
      await _repairInvalidWorkingDirectories(persist: false);
      await _catalogStore.save(_servers);
      await _refreshGitManagedFlags();
      final changedExecIds = <String>{};
      for (final s in _servers) {
        if (s.builtIn || !s.shouldAutoStartByHub) continue;
        final prev = prevExec[s.id];
        if (prev == null) {
          changedExecIds.add(s.id);
          continue;
        }
        if (prev.transport != s.transport ||
            prev.command != s.command ||
            prev.url != s.url ||
            !listEquals(prev.args, s.args)) {
          changedExecIds.add(s.id);
        }
      }
      return changedExecIds;
    });
    final changedExecIds = outcome;
    final isAutoPull = webDavSync.isAutomaticPullInFlight;
    if (isAutoPull && changedExecIds.isNotEmpty) {
      final joined = changedExecIds.join(tr('、', ', '));
      _lastMessage = tr(
        '已从 WebDAV 合并清单（共 ${doc.servers.length} 个 MCP）；'
            '以下服务的命令或端点已变更，自动同步未重启它们，请核对后手动重启：$joined',
        'Merged catalog from WebDAV (${doc.servers.length} MCPs); '
            'command/URL changed for $joined — skipped auto-restart, please review and restart manually.',
      );
    } else {
      _lastMessage = tr(
        '已从 WebDAV 合并清单（共 ${doc.servers.length} 个 MCP）',
        'Merged catalog from WebDAV (${doc.servers.length} MCPs)',
      );
    }
    notifyListeners();
    await refreshClientStatus();
    // 批量下载仍需恢复开关和路径，避免按旧开关提前执行刚下载的命令。
    if (hubConfiguration.downloading) {
      _deferredAutoStartAfterDownload = true;
      return;
    }
    await autoStartEnabledServers(
      excludeIds: isAutoPull ? changedExecIds : const {},
    );
  }

  Future<void> _ensureBuiltInHubMcp({bool persist = true}) async {
    await _withCatalogLock(() async {
      final index = _servers.indexWhere(
        (s) => s.id == HubMcpConstants.serverKey,
      );
      final builtIn = McpServerEntry(
        id: HubMcpConstants.serverKey,
        name: AppBrand.displayName,
        transport: McpTransport.http,
        url: hubEndpointUrl,
        enabled: true,
        builtIn: true,
        notes: tr(
          '内置：通过 AI 管理当前 Hub（添加仓库、启停服务、配置客户端等）',
          'Built-in: use AI to manage this Hub (add repositories, toggle services, configure clients, and more)',
        ),
        updatedAt: DateTime.now().millisecondsSinceEpoch,
      );

      var changed = false;
      if (index < 0) {
        _setServers([builtIn, ..._servers]);
        changed = true;
      } else {
        final existing = _servers[index];
        if (existing.name != AppBrand.displayName ||
            existing.transport != McpTransport.http ||
            existing.url != hubEndpointUrl ||
            !existing.builtIn ||
            existing.notes != builtIn.notes) {
          final next = [..._servers];
          next[index] = existing.copyWith(
            name: AppBrand.displayName,
            transport: McpTransport.http,
            url: hubEndpointUrl,
            builtIn: true,
            notes: builtIn.notes,
          );
          _setServers(next);
          changed = true;
        }
      }
      if (persist && changed) await _persist(scheduleRemote: false);
    });
  }

  void _syncBuiltInUrl() {
    final index = _servers.indexWhere((s) => s.id == HubMcpConstants.serverKey);
    if (index < 0) return;
    if (_servers[index].url == hubEndpointUrl) return;
    unawaited(
      _withCatalogLock(() async {
        if (_disposed) return;
        final idx = _servers.indexWhere(
          (s) => s.id == HubMcpConstants.serverKey,
        );
        if (idx < 0 || _servers[idx].url == hubEndpointUrl) return;
        final next = [..._servers];
        next[idx] = next[idx].copyWith(url: hubEndpointUrl);
        _setServers(next);
        await _persist(scheduleRemote: false);
      }),
    );
    unawaited(refreshClientStatus());
  }

  Future<void> _syncHubMcpHost() async {
    McpServerEntry? hub;
    for (final s in _servers) {
      if (s.id == HubMcpConstants.serverKey) {
        hub = s;
        break;
      }
    }
    await hubMcpHost.syncWithSettings(enabled: hub?.enabled ?? true);
  }

  Future<void> _refreshConfiguredClientsForHubTokenRotation() async {
    final token = hubMcpHost.authToken;
    if (!hubMcpHost.isRunning || token == null || token.isEmpty) return;
    if (_disposed || _shuttingDown) return;
    final removeIds = webDavSync.tombstones.keys.toSet();
    final extraHeaders = _hubClientExtraHeaders;
    var refreshedAny = false;
    for (final platform in AgentPlatforms.mcpConfigurable) {
      final report = _clientAlignReports[platform.id];
      if (report == null) continue;
      if (report.status == McpClientAlignStatus.fileMissing ||
          report.status == McpClientAlignStatus.platformUnsupported ||
          report.status == McpClientAlignStatus.pathUnresolved ||
          report.status == McpClientAlignStatus.parseError) {
        continue;
      }
      final hasHubMcp = !report.missingServerIds.contains(
        HubMcpConstants.serverKey,
      );
      final hasHeaderDiff = report.fieldDiffs.any(
        (d) =>
            d.serverId == HubMcpConstants.serverKey &&
            (d.field == 'headers' || d.field == 'http_headers'),
      );
      if (hasHubMcp && hasHeaderDiff) {
        await McpClientConfigurator.configure(
          platform.id,
          servers: _servers,
          removeIds: removeIds,
          extraHeadersByServerId: extraHeaders,
        );
        refreshedAny = true;
      }
    }
    if (refreshedAny && !_disposed && !_shuttingDown) {
      await refreshClientStatus();
    }
  }

  Future<void> refreshClientStatus() async {
    for (final platform in AgentPlatforms.mcpConfigurable) {
      _clientAlignReports[platform.id] = null;
    }
    _notify();
    final extraHeaders = _hubClientExtraHeaders;
    final results = await Future.wait([
      for (final platform in AgentPlatforms.mcpConfigurable)
        McpClientConfigurator.diagnoseAll(
          platform.id,
          servers: _servers,
          extraHeadersByServerId: extraHeaders,
        ).then((report) => MapEntry(platform.id, report)),
    ]);
    if (_disposed) return;
    for (final entry in results) {
      _clientAlignReports[entry.key] = entry.value;
    }
    _notify();
    await refreshCursorItemCounts(refreshPlugins: false);
  }

  /// Re-read Antigravity's installed MCP / Skill / Command / Rule / Hook counts.
  Future<void> refreshCursorItemCounts({
    bool notify = true,
    bool refreshPlugins = true,
  }) async {
    if (_disposed) return;
    var changed = false;
    try {
      final nextCounts = await _cursorItemCounter.load();
      if (nextCounts != cursorItemCounts) {
        cursorItemCounts = nextCounts;
        changed = true;
      }
    } catch (_) {}
    if (refreshPlugins) {
      await antigravityPlugins.refreshLocalPlugins(notify: false);
    }
    if (_disposed) return;
    if (notify && changed) {
      notifyListeners();
      if (!_loading) {
        changeDiff.scheduleUncommittedBadgeRefresh();
      }
    }
  }

  /// 已启用且有启动命令的 MCP 在 Hub 启动时自动拉起。
  /// 不再依赖单独的 autoStart 开关，避免「已启用却不启动」。
  Future<void> autoStartEnabledServers({Set<String> excludeIds = const {}}) async {
    if (_shuttingDown) return;
    final eligible = [
      for (final server in _servers)
        if (!excludeIds.contains(server.id) &&
            server.shouldAutoStartByHub &&
            !isNeedsClone(server))
          server,
    ];
    if (eligible.isNotEmpty) {
      await Future.wait([
        for (final server in eligible) _processManager.start(server),
      ]);
    }
    notifyListeners();
  }

  Future<void> setEnabled(String id, bool enabled) async {
    final updated = await _withCatalogLock(() async {
      final index = _servers.indexWhere((s) => s.id == id);
      if (index < 0) return null;
      final next = [..._servers];
      // 开/关不 bump updatedAt，避免 WebDAV 把本机开关当成清单变更
      final current = next[index];
      next[index] = current.copyWith(
        enabled: enabled,
        // 启用可拉起的 MCP 时同步标记，便于列表展示「自动」
        autoStart: enabled && current.canHubStartProcess
            ? true
            : current.autoStart,
      );
      _setServers(next);
      await _persist(scheduleRemote: false);
      return next[index];
    });
    if (updated == null) return;
    if (id.toLowerCase() == HubMcpConstants.serverKey.toLowerCase()) {
      await _syncHubMcpHost();
    } else if (updated.canHubStartProcess) {
      if (enabled && updated.shouldAutoStartByHub && !isNeedsClone(updated)) {
        await _processManager.start(updated);
      } else if (!enabled) {
        await _processManager.stop(id);
      }
    }
    notifyListeners();
    final sync = await configureAllClients(log: false);
    _lastSetEnabledOk = sync.ok;
    if (sync.ok) {
      _lastMessage = enabled
          ? tr(
              '已启用 $id 并同步到已登记客户端',
              'Enabled $id and synced to registered clients',
            )
          : tr(
              '已停用 $id 并同步到已登记客户端',
              'Disabled $id and synced to registered clients',
            );
      notifyListeners();
    }
    await _logRecorder.record(
      category: OperationLogCategory.mcp,
      action: enabled
          ? tr('启用 MCP', 'Enable MCP')
          : tr('停用 MCP', 'Disable MCP'),
      target: id,
      ok: sync.ok,
      message: _lastMessage ?? sync.message,
    );
  }

  Future<String> addServer({
    required String name,
    required McpTransport transport,
    String? repoUrl,
    String? command,
    List<String> args = const [],
    Map<String, String> env = const {},
    String? cwd,
    String? url,
    bool enabled = true,
    bool? autoStart,
    bool cloneRepo = true,
  }) async {
    final fromUrl = RepoName.fromGitUrl(repoUrl);
    final resolvedName = name.trim().isNotEmpty ? name.trim() : (fromUrl ?? '');
    final id = _slug(resolvedName.isNotEmpty ? resolvedName : fromUrl ?? '');
    if (!RepoName.isValidServerId(id)) {
      throw StateError(
        tr('非法的 MCP 名称或 ID：$id', 'Invalid MCP name or ID: $id'),
      );
    }
    if (id.toLowerCase() == HubMcpConstants.serverKey.toLowerCase()) {
      throw StateError(
        tr(
          '不可使用保留名称：${HubMcpConstants.serverKey}',
          'Reserved name cannot be used: ${HubMcpConstants.serverKey}',
        ),
      );
    }
    if (serverById(id) != null || _addingServerIds.contains(id)) {
      throw StateError(
        tr('已存在同名 MCP：$id', 'An MCP with the same name already exists: $id'),
      );
    }

    _addingServerIds.add(id);
    try {
      String? localPath;
      final root = McpPaths.serversRoot;
      if (root != null) {
        localPath = p.join(root, id);
      }

      if (cloneRepo && repoUrl != null && repoUrl.trim().isNotEmpty) {
        final result = await _repoService.clone(id: id, repoUrl: repoUrl.trim());
        _lastMessage = result.message;
        if (!result.ok) {
          notifyListeners();
          await _logRecorder.record(
            category: OperationLogCategory.mcp,
            action: tr('添加 MCP', 'Add MCP'),
            target: resolvedName.isNotEmpty ? resolvedName : id,
            ok: false,
            message: result.message,
          );
          throw StateError(result.message);
        }
        localPath = result.localPath ?? localPath;
        if (localPath != null && localPath.isNotEmpty) {
          final postPull = await McpRepoPostPull.apply(localPath: localPath);
          if (!postPull.ok) {
            _lastMessage = McpRepoService.joinMessages([
              result.message,
              postPull.message,
            ]);
            notifyListeners();
            await _logRecorder.record(
              category: OperationLogCategory.mcp,
              action: tr('添加 MCP', 'Add MCP'),
              target: resolvedName.isNotEmpty ? resolvedName : id,
              ok: false,
              message: _lastMessage!,
            );
            throw StateError(postPull.message);
          }
          _lastMessage = McpRepoService.joinMessages([
            result.message,
            postPull.message,
          ]);
        }
      }

      final trimmedCommand = command?.trim();
      final resolvedCommand = (trimmedCommand == null || trimmedCommand.isEmpty)
          ? null
          : trimmedCommand;
      // 有启动命令的 MCP 默认自动启动。
      final resolvedAutoStart =
          autoStart ?? (enabled && resolvedCommand != null);

      final entry = McpServerEntry(
        id: id,
        name: resolvedName.isNotEmpty ? resolvedName : id,
        transport: transport,
        repoUrl: repoUrl?.trim(),
        localPath: localPath,
        command: resolvedCommand,
        args: args,
        env: env,
        cwd: cwd?.trim().isEmpty == true ? null : cwd?.trim(),
        url: url?.trim(),
        enabled: enabled,
        autoStart: resolvedAutoStart,
        updatedAt: DateTime.now().millisecondsSinceEpoch,
      );

      await _withCatalogLock(() async {
        if (serverById(entry.id) != null) {
          throw StateError(
            tr(
              '已存在同名 MCP：$id',
              'An MCP with the same name already exists: $id',
            ),
          );
        }
        _setServers([..._servers, entry]);
        await _persist();
        await _refreshGitManagedFlags();
      });
      if (entry.shouldAutoStartByHub) {
        await _processManager.start(entry);
      }
      _lastMessage = tr('已添加 ${entry.name}', 'Added ${entry.name}');
      notifyListeners();
      await _logRecorder.record(
        category: OperationLogCategory.mcp,
        action: tr('添加 MCP', 'Add MCP'),
        target: entry.name,
        ok: true,
        message: _lastMessage!,
      );
      await refreshClientStatus();
      return entry.id;
    } finally {
      _addingServerIds.remove(id);
    }
  }

  Future<void> updateServer(String id) async {
    McpServerEntry? server;
    for (final s in _servers) {
      if (s.id == id) {
        server = s;
        break;
      }
    }
    if (server == null) {
      throw StateError(tr('未找到 MCP：$id', 'MCP not found: $id'));
    }
    if (server.builtIn) {
      throw StateError(
        tr('内置 hubMCP 无需执行 git pull', 'Built-in hubMCP does not need git pull'),
      );
    }
    final path = server.localPath;
    if (path == null || path.isEmpty) {
      throw StateError(
        tr('缺少本地仓库路径，无法更新', 'No local repository path; cannot update'),
      );
    }
    if (!await _repoService.isHubGitCheckout(path)) {
      throw StateError(
        tr(
          '非 Hub 管理的 Git 仓库，无法更新',
          'This is not a Git repository managed by Hub; cannot update',
        ),
      );
    }
    final sw = Stopwatch()..start();
    final wasRunning = processState(id).status == McpProcessStatus.running;
    final result = await _repoService.updateCheckout(localPath: path);
    _lastMessage = '${server.name}: ${result.message}';
    notifyListeners();
    if (!result.ok) {
      await _logRecorder.record(
        category: OperationLogCategory.mcp,
        action: tr('更新 MCP 仓库', 'Update MCP repository'),
        target: server.name,
        ok: false,
        message: _lastMessage!,
        durationMs: sw.elapsedMilliseconds,
      );
      throw StateError(result.message);
    }
    if (wasRunning && server.shouldAutoStartByHub) {
      await _processManager.start(server);
      _lastMessage = tr(
        '${server.name}：${result.message}（进程已重启）',
        '${server.name}: ${result.message} (process restarted)',
      );
      notifyListeners();
    }
    await _logRecorder.record(
      category: OperationLogCategory.mcp,
      action: tr('更新 MCP 仓库', 'Update MCP repository'),
      target: server.name,
      ok: true,
      message: _lastMessage!,
      durationMs: sw.elapsedMilliseconds,
    );
  }

  Future<void> updateAllServers() async {
    final sw = Stopwatch()..start();
    await _refreshGitManagedFlags();
    final withPath = _servers
        .where((s) => !s.builtIn && isGitManaged(s.id))
        .toList();
    if (withPath.isEmpty) {
      _lastUpdateAllOk = true;
      _lastMessage = tr('暂无可更新的本地仓库', 'No local repositories can be updated');
      notifyListeners();
      return;
    }
    final lines = <String>[];
    var failCount = 0;
    for (final server in withPath) {
      final wasRunning =
          processState(server.id).status == McpProcessStatus.running;
      final result = await _repoService.updateCheckout(
        localPath: server.localPath!,
      );
      var line = '${server.name}: ${result.message}';
      if (!result.ok) {
        failCount++;
      } else if (wasRunning && server.shouldAutoStartByHub) {
        await _processManager.start(server);
        line = tr('$line（进程已重启）', '$line (process restarted)');
      }
      lines.add(line);
    }
    _lastUpdateAllOk = failCount == 0;
    final summary = failCount == 0
        ? tr('已更新 ${lines.length} 个仓库', 'Updated ${lines.length} repositories')
        : tr(
            '部分失败（${lines.length - failCount} 项成功 / $failCount 项失败）',
            'Partially failed (${lines.length - failCount} succeeded / $failCount failed)',
          );
    _lastMessage = '$summary\n${lines.join('\n')}';
    notifyListeners();
    await _logRecorder.record(
      category: OperationLogCategory.mcp,
      action: tr('更新全部 MCP 仓库', 'Update all MCP repositories'),
      target: tr('全部仓库', 'All repositories'),
      ok: failCount == 0,
      partial: failCount > 0 && failCount < lines.length,
      message: _lastMessage!,
      durationMs: sw.elapsedMilliseconds,
    );
  }

  Future<void> removeServer(String id) async {
    if (id.toLowerCase() == HubMcpConstants.serverKey.toLowerCase()) {
      throw StateError(
        tr('内置 hubMCP 不可移除', 'Built-in hubMCP cannot be removed'),
      );
    }
    final deleteMsg = await _withCatalogLock(() async {
      McpServerEntry? server;
      for (final s in _servers) {
        if (s.id == id) {
          server = s;
          break;
        }
      }
      await _processManager.removeState(id);

      String? msg;
      final path = server?.localPath;
      if (path != null && path.isNotEmpty) {
        final result = await _repoService.deleteLocal(localPath: path);
        msg = result.message;
        if (!result.ok) {
          _lastMessage = tr(
            '进程已停止，但删除本地目录失败：$msg',
            'Process stopped, but deleting the local directory failed: $msg',
          );
          notifyListeners();
          await _logRecorder.record(
            category: OperationLogCategory.mcp,
            action: tr('移除 MCP', 'Remove MCP'),
            target: id,
            ok: false,
            message: _lastMessage!,
          );
          throw StateError(msg);
        }
      }

      await webDavSync.rememberTombstoneAndPersist(id);
      _setServers(_servers.where((s) => s.id != id).toList());
      await _persist();
      await _refreshGitManagedFlags();
      return msg;
    });
    _lastMessage = deleteMsg == null
        ? tr('已移除 $id', 'Removed $id')
        : tr('已移除 $id；$deleteMsg', 'Removed $id; $deleteMsg');
    notifyListeners();
    await _logRecorder.record(
      category: OperationLogCategory.mcp,
      action: tr('移除 MCP', 'Remove MCP'),
      target: id,
      ok: true,
      message: _lastMessage!,
    );
    await refreshClientStatus();
  }

  Future<void> startServer(String id) async {
    if (id.toLowerCase() == HubMcpConstants.serverKey.toLowerCase()) {
      await hubMcpHost.start();
      _lastMessage = hubMcpHost.isRunning
          ? tr(
              'hubMCP 已启动：$hubEndpointUrl',
              'hubMCP started at $hubEndpointUrl',
            )
          : (hubMcpHost.lastError ?? tr('启动失败', 'Failed to start'));
      notifyListeners();
      if (hubMcpHost.isRunning) {
        await refreshClientStatus();
        await _refreshConfiguredClientsForHubTokenRotation();
      }
      await _logRecorder.record(
        category: OperationLogCategory.mcp,
        action: tr('启动 MCP 服务', 'Start MCP server'),
        target: id,
        ok: hubMcpHost.isRunning,
        message: _lastMessage!,
      );
      return;
    }
    McpServerEntry? server;
    for (final s in _servers) {
      if (s.id == id) {
        server = s;
        break;
      }
    }
    if (server == null) return;
    final state = await _processManager.start(server);
    _lastMessage = switch (state.status) {
      McpProcessStatus.running => tr(
        '已启动 ${server.name}（pid ${state.pid}）',
        'Started ${server.name} (pid ${state.pid})',
      ),
      McpProcessStatus.error =>
        state.lastError ?? tr('启动失败', 'Failed to start'),
      _ => state.lastError ?? tr('未启动', 'Not started'),
    };
    notifyListeners();
    await _logRecorder.record(
      category: OperationLogCategory.mcp,
      action: tr('启动 MCP 服务', 'Start MCP server'),
      target: server.name,
      ok: state.status == McpProcessStatus.running,
      message: _lastMessage!,
    );
  }

  Future<void> stopServer(String id) async {
    if (id.toLowerCase() == HubMcpConstants.serverKey.toLowerCase()) {
      await hubMcpHost.stop();
      _lastMessage = tr('hubMCP 已停止', 'hubMCP stopped');
      notifyListeners();
      await _logRecorder.record(
        category: OperationLogCategory.mcp,
        action: tr('停止 MCP 服务', 'Stop MCP server'),
        target: id,
        ok: true,
        message: _lastMessage!,
      );
      return;
    }
    await _processManager.stop(id);
    _lastMessage = tr('已停止 $id', 'Stopped $id');
    notifyListeners();
    await _logRecorder.record(
      category: OperationLogCategory.mcp,
      action: tr('停止 MCP 服务', 'Stop MCP server'),
      target: id,
      ok: true,
      message: _lastMessage!,
    );
  }

  Future<McpConfigureResult> configureClient(AgentPlatformId platform) async {
    final sw = Stopwatch()..start();
    final removeIds = webDavSync.tombstones.keys.toSet();
    final result = await McpClientConfigurator.configure(
      platform,
      servers: _servers,
      removeIds: removeIds,
      extraHeadersByServerId: _hubClientExtraHeaders,
    );
    _lastMessage = result.message;
    await _logRecorder.record(
      category: OperationLogCategory.mcp,
      action: tr('写入客户端 MCP 配置', 'Write client MCP config'),
      target: platform.label,
      ok: result.ok,
      message: result.message,
      durationMs: sw.elapsedMilliseconds,
    );
    await refreshClientStatus();
    notifyListeners();
    return result;
  }

  Future<McpConfigureResult> configureAllClients({bool log = true}) async {
    final sw = Stopwatch()..start();
    final removeIds = webDavSync.tombstones.keys.toSet();
    final extraHeaders = _hubClientExtraHeaders;
    final results = <McpConfigureResult>[];
    for (final platform in AgentPlatforms.mcpConfigurable) {
      results.add(
        await McpClientConfigurator.configure(
          platform.id,
          servers: _servers,
          removeIds: removeIds,
          extraHeadersByServerId: extraHeaders,
        ),
      );
    }
    final message = results.map((r) => r.message).join(tr('；', '; '));
    final ok = results.every((r) => r.ok);
    _lastMessage = message;
    if (log) {
      await _logRecorder.record(
        category: OperationLogCategory.mcp,
        action: tr('一键配置全部客户端 MCP', 'Configure all client MCPs'),
        target: tr('全部支持客户端', 'All supported clients'),
        ok: ok,
        message: message,
        durationMs: sw.elapsedMilliseconds,
      );
    }
    notifyListeners();
    await refreshClientStatus();
    return McpConfigureResult(ok: ok, message: message);
  }

  /// 从 Cursor / Codex / OpenCode 配置导入 Hub 未登记的 MCP。
  Future<McpClientImportResult> importMissingFromClients() async {
    final sw = Stopwatch()..start();
    final result = await McpClientConfigurator.importMissingServers(
      hubServers: _servers,
    );
    if (!result.ok || result.imported.isEmpty) {
      _lastMessage = result.message;
      await _logRecorder.record(
        category: OperationLogCategory.mcp,
        action: tr('从客户端导入 MCP', 'Import MCP from clients'),
        target: tr('全部客户端', 'All clients'),
        ok: result.ok,
        message: result.message,
        durationMs: sw.elapsedMilliseconds,
      );
      notifyListeners();
      return result;
    }
    await _mergeImportedServers(result.imported);
    _lastMessage = tr(
      '已导入 ${result.importedCount} 个 MCP：${result.imported.map((s) => s.id).join('、')}',
      'Imported ${result.importedCount} MCPs: ${result.imported.map((s) => s.id).join(', ')}',
    );
    await _logRecorder.record(
      category: OperationLogCategory.mcp,
      action: tr('从客户端导入 MCP', 'Import MCP from clients'),
      target: tr('全部客户端', 'All clients'),
      ok: true,
      message: _lastMessage!,
      durationMs: sw.elapsedMilliseconds,
    );
    notifyListeners();
    return result.copyWith(message: _lastMessage!);
  }

  Future<void> _mergeImportedServers(List<McpServerEntry> imported) async {
    await _withCatalogLock(() async {
      final existing = {for (final s in _servers) s.id: s};
      final root = McpPaths.serversRoot;
      var next = List<McpServerEntry>.from(_servers);
      var changed = false;
      for (final server in imported) {
        if (!RepoName.isValidServerId(server.id)) continue;
        if (existing.containsKey(server.id)) continue;
        final localPath = root == null ? null : p.join(root, server.id);
        final merged = server.copyWith(localPath: localPath);
        next.add(
          merged.canHubStartProcess && merged.enabled
              ? merged.copyWith(autoStart: true)
              : merged,
        );
        existing[server.id] = server;
        changed = true;
      }
      if (changed) {
        _setServers(next);
        await _persist();
        await _refreshGitManagedFlags();
      }
    });
  }

  Future<bool> testWebDav(WebDavConfig config) =>
      webDavSync.testConnection(config);

  Future<void> saveWebDavConfig(WebDavConfig config) async {
    webDavConfig = config;
    await _webDavConfigStore.save(config);
    webDavSync.stopPolling();
    if (config.enabled && config.isConfigured) {
      if (config.autoPull) {
        unawaited(webDavSync.mergeNow(automatic: true));
      }
      await webDavSync.startPolling();
      if (config.autoSync) {
        webDavSync.schedulePush();
      }
    }
    _lastMessage = config.enabled
        ? tr('已保存并启用 WebDAV', 'WebDAV saved and enabled')
        : tr('已停用 WebDAV', 'WebDAV disabled');
    notifyListeners();
  }

  bool get isWebDavReady => webDavConfig.enabled && webDavConfig.isConfigured;

  bool get isWebDavSyncing => webDavSync.status == CatalogSyncStatus.syncing;

  bool get isSyncBusy =>
      hubConfiguration.busy ||
      isWebDavSyncing ||
      skillSync.status == SkillSyncStatus.syncing ||
      antigravityPlugins.status == SkillSyncStatus.syncing;

  Future<DateTime?> peekRemoteCatalogUploadedAt() {
    return webDavSync.peekCatalogUploadedAt();
  }

  Future<DateTime?> peekRemoteResourceUploadedAt(AgentResourceKind resource) {
    return skillSync.peekRemoteUploadedAt(resource);
  }

  Future<void> _runCatalogSyncLogged({
    required String action,
    required Future<void> Function() run,
    required String Function() successMessage,
    required String Function(String error) failureMessage,
  }) async {
    if (!_ensureWebDavReadyForManualSync(catalogAction: action)) return;
    final sw = Stopwatch()..start();
    final warnings = UploadSizeWarnings();
    await warnings.run(run);
    final ok = webDavSync.status == CatalogSyncStatus.success;
    _lastMessage = ok
        ? successMessage()
        : failureMessage(webDavSync.lastError ?? tr('未知错误', 'Unknown error'));
    _lastMessage = warnings.prependTo(_lastMessage!);
    await _logRecorder.recordWebDavCatalog(
      action: action,
      ok: ok,
      message: _lastMessage!,
      durationMs: sw.elapsedMilliseconds,
    );
    changeDiff.scheduleUncommittedBadgeRefresh();
    _notify();
  }

  Future<void> syncWebDavNow() => _runCatalogSyncLogged(
    action: tr('同步 MCP 清单（合并并上传）', 'Sync MCP catalog (merge & upload)'),
    run: webDavSync.syncNow,
    successMessage: () =>
        tr('WebDAV 合并与上传完成', 'WebDAV merge and upload complete'),
    failureMessage: (err) =>
        tr('合并/上传失败：$err', 'Merge/upload failed: $err'),
  );

  /// 用远端 catalog.zip 覆盖本机 MCP 清单（不合并）。
  Future<void> pullWebDavNow() => _runCatalogSyncLogged(
    action: tr(
      '下载 MCP 清单（覆盖本机）',
      'Download MCP catalog (replace local)',
    ),
    run: webDavSync.pullNow,
    successMessage: () => webDavSync.lastOpSkipped
        ? tr('MCP 清单无变动，已跳过下载', 'MCP catalog unchanged; download skipped')
        : (webDavSync.catalogUploadedAt == null
              ? tr(
                  '已从 WebDAV 下载并覆盖本机 MCP 清单',
                  'Downloaded and replaced the MCP catalog from WebDAV',
                )
              : tr(
                  '已从 WebDAV 下载并覆盖本机 MCP 清单（远端版本 ${formatPackageTime(webDavSync.catalogUploadedAt)}）',
                  'Downloaded and replaced the MCP catalog from WebDAV (remote version ${formatPackageTime(webDavSync.catalogUploadedAt)})',
                )),
    failureMessage: (err) => tr('下载失败：$err', 'Download failed: $err'),
  );

  /// 下载 catalog.zip 后与本机三路合并。
  Future<void> mergeWebDavNow() => _runCatalogSyncLogged(
    action: tr('合并 MCP 清单', 'Merge MCP catalog'),
    run: webDavSync.mergeNow,
    successMessage: () => webDavSync.lastOpSkipped
        ? tr('MCP 清单无变动，已跳过合并', 'MCP catalog unchanged; merge skipped')
        : tr('已从 WebDAV 合并 MCP 清单', 'Merged the MCP catalog from WebDAV'),
    failureMessage: (err) => tr('合并失败：$err', 'Merge failed: $err'),
  );

  /// 把本机 MCP 清单打成 catalog.zip 覆盖上传。
  Future<void> pushWebDavNow() => _runCatalogSyncLogged(
    action: tr('上传 MCP 清单', 'Upload MCP catalog'),
    run: webDavSync.pushNow,
    successMessage: () => webDavSync.lastOpSkipped
        ? tr('MCP 清单无变动，已跳过上传', 'MCP catalog unchanged; upload skipped')
        : tr(
            '已将 MCP 清单压缩包上传到 WebDAV',
            'Uploaded the MCP catalog archive to WebDAV',
          ),
    failureMessage: (err) => tr('上传失败：$err', 'Upload failed: $err'),
  );

  bool _ensureWebDavReadyForManualSync({String? catalogAction}) {
    if (!isWebDavReady) {
      _lastMessage = tr('请先启用并配置 WebDAV', 'Enable and configure WebDAV first');
      if (catalogAction != null) {
        unawaited(
          _logRecorder.recordWebDavCatalog(
            action: catalogAction,
            ok: false,
            message: _lastMessage!,
          ),
        );
      }
      notifyListeners();
      return false;
    }
    if (isSyncBusy) {
      _lastMessage = tr(
        '正在下载或上传，请稍候',
        'Download/upload in progress; please wait',
      );
      if (catalogAction != null) {
        unawaited(
          _logRecorder.recordWebDavCatalog(
            action: catalogAction,
            ok: false,
            message: _lastMessage!,
          ),
        );
      }
      notifyListeners();
      return false;
    }
    return true;
  }

  Future<SkillSyncResult> syncSkillsFromWebDav(SkillTarget target) =>
      syncResourceFromWebDav(AgentResourceKind.skill, target);

  Future<SkillSyncResult> pushSkillsToWebDav(SkillTarget target) =>
      pushResourceToWebDav(AgentResourceKind.skill, target);

  Future<SkillSyncResult> syncResourceFromWebDav(
    AgentResourceKind resource,
    SkillTarget target,
  ) async {
    final result = await _logRecorder.runSkillSyncLogged(
      category: OperationLogCategory.sync,
      action: tr('下载 ${resource.label}', 'Download ${resource.label}'),
      target: target.label,
      run: () => skillSync.syncResourceFromWebDav(resource, target),
    );
    _lastMessage = result.message;
    notifyListeners();
    return result;
  }

  Future<SkillSyncResult> pushResourceToWebDav(
    AgentResourceKind resource,
    SkillTarget target,
  ) async {
    final result = await _logRecorder.runSkillSyncLogged(
      category: OperationLogCategory.sync,
      action: tr('上传 ${resource.label}', 'Upload ${resource.label}'),
      target: target.label,
      run: () => skillSync.pushResourceToWebDav(resource, target),
    );
    _lastMessage = result.message;
    changeDiff.scheduleUncommittedBadgeRefresh();
    notifyListeners();
    return result;
  }

  Future<SkillSyncResult> syncResourceToAllTargets(
    AgentResourceKind resource,
  ) async {
    final result = await _logRecorder.runSkillSyncLogged(
      category: OperationLogCategory.sync,
      action: tr(
        '下载 ${resource.label} 到缓存',
        'Download ${resource.label} to cache',
      ),
      target: 'Antigravity',
      run: () => skillSync.syncResourceToAllTargets(resource),
    );
    _lastMessage = result.message;
    notifyListeners();
    return result;
  }

  Future<SkillSyncResult> pushResourceToAllTargets(
    AgentResourceKind resource,
  ) async {
    final result = await _logRecorder.runSkillSyncLogged(
      category: OperationLogCategory.sync,
      action: tr('上传 ${resource.label}', 'Upload ${resource.label}'),
      target: 'Antigravity',
      run: () => skillSync.pushResourceToAllTargets(resource),
    );
    _lastMessage = result.message;
    changeDiff.scheduleUncommittedBadgeRefresh();
    notifyListeners();
    return result;
  }

  Future<SkillSyncResult> mergeResourceToAllTargets(
    AgentResourceKind resource,
  ) async {
    final result = await _logRecorder.runSkillSyncLogged(
      category: OperationLogCategory.sync,
      action: tr(
        '合并 ${resource.label} 到缓存',
        'Merge ${resource.label} into cache',
      ),
      target: 'Antigravity',
      run: () => skillSync.mergeResourceToAllTargets(resource),
    );
    _lastMessage = result.message;
    notifyListeners();
    return result;
  }

  Future<SkillSyncResult> convertResourceFromCursor(
    AgentResourceKind resource, {
    SkillTarget target = SkillTarget.codex,
  }) async {
    final result = await _logRecorder.runSkillSyncLogged(
      category: OperationLogCategory.convert,
      action: tr('转换 ${resource.label}', 'Convert ${resource.label}'),
      target: 'Antigravity → ${target.label}',
      run: () => skillSync.convertFromCursor(resource, target: target),
    );
    _lastMessage = result.message;
    changeDiff.scheduleUncommittedBadgeRefresh();
    notifyListeners();
    return result;
  }

  /// 转换单个资源到全部可转换目标（不碰缓存，只读 Cursor 正式目录）。
  Future<SkillSyncResult> convertResourceToAllTargets(
    AgentResourceKind resource,
  ) async {
    final result = await _logRecorder.runSkillSyncLogged(
      category: OperationLogCategory.convert,
      action: tr('一键转换 ${resource.label}', 'Convert ${resource.label} to all'),
      target: tr('全部可转换客户端', 'All convertible targets'),
      run: () => skillSync.convertResourceToAllTargets(resource),
    );
    _lastMessage = result.message;
    changeDiff.scheduleUncommittedBadgeRefresh();
    notifyListeners();
    return result;
  }

  /// 一键转换全部可转换资源（Cursor → Codex / OpenCode）。
  Future<SkillSyncResult> convertAllResourcesFromCursor() async {
    final result = await _logRecorder.runSkillSyncLogged(
      category: OperationLogCategory.convert,
      action: tr('转换文件夹资源', 'Convert Folder resources'),
      target: tr('全部资源 → 全部可转换客户端', 'All resources → All targets'),
      run: () => skillSync.convertAllFromCursor(),
    );
    _lastMessage = result.message;
    changeDiff.scheduleUncommittedBadgeRefresh();
    notifyListeners();
    return result;
  }

  Future<SkillSyncResult> syncAllSkillsFromWebDav() async {
    return syncResourceToAllTargets(AgentResourceKind.skill);
  }

  Future<SkillSyncResult> pushAllSkillsToWebDav() async {
    return pushResourceToAllTargets(AgentResourceKind.skill);
  }

  Future<SkillSyncResult> syncAllResourcesFromWebDav() async {
    final result = await _logRecorder.runSkillSyncLogged(
      category: OperationLogCategory.sync,
      action: tr('下载全部文件夹资源', 'Download all folder resources'),
      target: tr('全部文件夹资源', 'All folder resources'),
      run: () => skillSync.syncAllResourcesFromWebDav(),
    );
    _lastMessage = result.message;
    notifyListeners();
    return result;
  }

  Future<SkillSyncResult> pushAllResourcesToWebDav() async {
    final result = await _logRecorder.runSkillSyncLogged(
      category: OperationLogCategory.sync,
      action: tr('上传全部文件夹资源', 'Upload all folder resources'),
      target: tr('全部文件夹资源', 'All folder resources'),
      run: () => skillSync.pushAllResourcesToWebDav(),
    );
    _lastMessage = result.message;
    changeDiff.scheduleUncommittedBadgeRefresh();
    notifyListeners();
    return result;
  }

  Future<SkillSyncResult> mergeAllResourcesFromWebDav() async {
    final result = await _logRecorder.runSkillSyncLogged(
      category: OperationLogCategory.sync,
      action: tr('合并全部文件夹资源', 'Merge all folder resources'),
      target: tr('全部文件夹资源', 'All folder resources'),
      run: () => skillSync.mergeAllResourcesFromWebDav(),
    );
    _lastMessage = result.message;
    notifyListeners();
    return result;
  }

  /// 用缓存覆盖正式 Cursor 目录（不自动转换；请另点「一键转换」）。
  Future<SkillSyncResult> applyResourceFromCache(
    AgentResourceKind resource,
  ) async {
    final result = await _logRecorder.runSkillSyncLogged(
      category: OperationLogCategory.apply,
      action: tr(
        '应用 ${resource.label} 到 Antigravity',
        'Apply ${resource.label} to Antigravity',
      ),
      target: 'Antigravity',
      run: () => skillSync.applyResourceFromCache(resource),
    );
    _lastMessage = result.message;
    await refreshCursorItemCounts();
    if (result.ok) {
      changeDiff.scheduleUncommittedBadgeRefresh();
    }
    _notify();
    return result;
  }

  Future<SkillSyncResult> applyAllResourcesFromCache() async {
    if (isSyncBusy) {
      return SkillSyncResult(
        ok: false,
        message: tr(
          '已有同步任务进行中，请稍候再应用缓存',
          'Another sync is in progress; please wait before applying cache',
        ),
      );
    }
    final result = await _logRecorder.runSkillSyncLogged(
      category: OperationLogCategory.apply,
      action: tr('应用文件夹资源', 'Apply Folder resources'),
      target: tr('全部资源 → Antigravity', 'All resources → Antigravity'),
      run: () async {
        final folders = await skillSync.applyAllResourcesFromCache();
        final agy = await antigravityPlugins.applyFromCache(
          skipIfCacheEmpty: true,
        );
        final message = agy.message.isEmpty
            ? folders.message
            : '${folders.message}${tr('；', '; ')}${agy.message}';
        return SkillSyncResult(
          ok: folders.ok && agy.ok,
          deployedFiles: folders.deployedFiles + agy.deployedFiles,
          packageCount: folders.packageCount + agy.packageCount,
          message: message,
        );
      },
    );
    _lastMessage = result.message;
    await refreshCursorItemCounts();
    if (result.ok) {
      changeDiff.scheduleUncommittedBadgeRefresh();
    }
    _notify();
    return result;
  }

  Future<({bool ok, String message})> restoreDiffFile(FileDiffItem item) async {
    final sw = Stopwatch()..start();
    final res = await changeDiff.restoreFileFromBefore(item);
    sw.stop();
    await _logRecorder.record(
      category: OperationLogCategory.apply,
      action: tr('单文件还原', 'Restore single file'),
      target: item.displayPath,
      ok: res.ok,
      message: res.message,
      durationMs: sw.elapsedMilliseconds,
      deployedFiles: res.ok ? 1 : 0,
    );
    _lastMessage = res.message;
    if (res.ok) {
      await refreshCursorItemCounts();
      changeDiff.scheduleUncommittedBadgeRefresh();
    }
    _notify();
    return res;
  }

  Future<SkillSyncResult> pullAntigravityPluginsFromWebDav() =>
      _maintenance.pullAntigravityPlugins();

  Future<SkillSyncResult> mergeAntigravityPluginsFromWebDav() =>
      _maintenance.mergeAntigravityPlugins();

  Future<SkillSyncResult> pushAntigravityPluginsToWebDav() =>
      _maintenance.pushAntigravityPlugins();

  Future<SkillSyncResult> applyAntigravityPluginsFromCache() =>
      _maintenance.applyAntigravityPlugins();

  Future<SkillSyncResult> forceApplyAntigravityPluginsFromCache() =>
      _maintenance.applyAntigravityPlugins(deferColdWhenRunning: false);

  Future<SkillSyncResult> restartAntigravityAndApplyPlugins() =>
      _maintenance.restartAntigravityAndApplyPlugins();

  Future<OrphanSkillDeleteResult> cleanOrphanSkills({
    required List<OrphanSkillEntry> selectedEntries,
    String? deleteObsoleteCodexCachePath,
    OrphanSkillsCleaner cleaner = const OrphanSkillsCleaner(),
  }) => _maintenance.cleanOrphanSkills(
    selectedEntries: selectedEntries,
    deleteObsoleteCodexCachePath: deleteObsoleteCodexCachePath,
    cleaner: cleaner,
  );

  Future<ConfigBackupResult> exportConfigBackup(String zipPath) async {
    final result = await _logRecorder.runBackupLogged(
      action: tr('导出配置备份', 'Export config backup'),
      target: zipPath,
      run: () => configBackup.exportToZip(zipPath: zipPath, servers: _servers),
      toResult: (r) => r,
    );
    _lastMessage = result.message;
    notifyListeners();
    return result;
  }

  Future<ConfigBackupResult> importConfigBackup(String zipPath) async {
    final payload = await _logRecorder.runBackupLogged(
      action: tr('导入恢复备份', 'Import config backup'),
      target: zipPath,
      run: () => configBackup.importFromZip(zipPath),
      toResult: (p) => p.result,
    );
    if (!payload.result.ok) {
      _lastMessage = payload.result.message;
      notifyListeners();
      return payload.result;
    }

    if (payload.servers != null) {
      await _applyImportedServers(payload.servers!);
      await autoStartEnabledServers();
    }

    await refreshClientStatus();
    changeDiff.scheduleUncommittedBadgeRefresh();
    _lastMessage = payload.result.message;
    notifyListeners();
    return payload.result;
  }

  Future<void> saveAutoBackupSettings(AutoBackupSettings settings) async {
    await autoConfigBackup.updateSettings(settings);
    _lastMessage = settings.enabled
        ? tr('已启用自动备份', 'Automatic backup enabled')
        : tr('已停用自动备份', 'Automatic backup disabled');
    notifyListeners();
  }

  Future<ConfigBackupResult> runAutoBackupNow() async {
    final result = await _logRecorder.runBackupLogged(
      action: tr('立即执行自动备份', 'Run auto backup now'),
      target: autoConfigBackup.effectiveDirectory,
      run: () => autoConfigBackup.backupNow(),
      toResult: (r) => r,
    );
    _lastMessage = result.message;
    notifyListeners();
    return result;
  }

  Future<ConfigBackupResult> cleanupExpiredAutoBackups() async {
    final result = await _logRecorder.runBackupLogged(
      action: tr('清理过期自动备份', 'Clean up expired auto backups'),
      target: autoConfigBackup.effectiveDirectory,
      run: () => autoConfigBackup.cleanupNow(),
      toResult: (r) => r,
    );
    _lastMessage = result.message;
    notifyListeners();
    return result;
  }

  /// 用备份清单替换非内置 MCP，并按本机 servers 根目录重写 localPath。
  Future<void> _applyImportedServers(List<McpServerEntry> imported) async {
    await _withCatalogLock(() async {
      final hubIndex = _servers.indexWhere(
        (s) => s.id == HubMcpConstants.serverKey,
      );
      final hub = hubIndex >= 0 ? _servers[hubIndex] : null;
      final root = McpPaths.serversRoot;
      _setServers([
        ?hub,
        for (final s in imported)
          if (!s.builtIn &&
              s.id != HubMcpConstants.serverKey &&
              RepoName.isValidServerId(s.id))
            s.copyWith(
              localPath: root == null ? s.localPath : p.join(root, s.id),
            ),
      ]);
      await _ensureBuiltInHubMcp(persist: false);
      await _persist();
    });
  }

  Future<void> _exportPlatformFormats() async {
    try {
      var version = 'unknown';
      try {
        final info = await PackageInfo.fromPlatform();
        if (info.version.trim().isNotEmpty) {
          version = info.version.trim();
        }
      } catch (_) {}
      await PlatformFormatsExporter.export(appVersion: version);
    } catch (_) {
      // 契约元数据刷新失败不影响 Hub 主流程。
    }
  }

  Future<void> saveLocalVariable(String id, String key, String value) async {
    final updated = await _withCatalogLock(() async {
      final s = _servers.firstWhere((s) => s.id == id);
      if (value.isEmpty ||
          !s.requiredEnvNames.contains(key) ||
          s.builtIn ||
          isSyncBusy) {
        throw StateError(tr('无法更新环境变量', 'Cannot update variable'));
      }
      final next = [
        for (final item in _servers)
          if (item.id == id)
            item.copyWith(env: {...item.env, key: value})
          else
            item,
      ];
      _setServers(next);
      await _catalogStore.save(_servers);
      return _servers.firstWhere((item) => item.id == id);
    });
    if (updated.canHubStartProcess &&
        _processManager.stateFor(id).status == McpProcessStatus.running) {
      await _processManager.start(updated);
    }
    final sync = await configureAllClients(log: false);
    _lastMessage = sync.ok
        ? tr(
            '已更新 $id 的本机变量 $key 并同步到已登记客户端',
            'Updated local variable $key for $id and synced to registered clients',
          )
        : tr(
            '已更新 $id 的本机变量 $key，但客户端同步失败：${sync.message}',
            'Updated local variable $key for $id, but client sync failed: ${sync.message}',
          );
    await _logRecorder.record(
      category: OperationLogCategory.mcp,
      action: tr('更新本机环境变量', 'Update local variable'),
      target: '$id:$key',
      ok: sync.ok,
      message: _lastMessage!,
    );
    notifyListeners();
  }

  Future<({bool ok, String message})> cloneServer(String id) {
    return _withCatalogLock(() async {
      final index = _servers.indexWhere((s) => s.id == id);
      if (index < 0) {
        return (ok: false, message: tr('未找到 MCP：$id', 'MCP not found: $id'));
      }
      final server = _servers[index];
      if (server.builtIn) {
        return (
          ok: false,
          message: tr('内置 hubMCP 无需克隆', 'Built-in hubMCP does not need cloning'),
        );
      }
      final repoUrl = server.repoUrl?.trim() ?? '';
      if (repoUrl.isEmpty) {
        return (
          ok: false,
          message: tr('该 MCP 未配置 Git 仓库地址', 'This MCP has no Git repository URL'),
        );
      }

      final sw = Stopwatch()..start();
      final result = await _repoService.clone(id: server.id, repoUrl: repoUrl);
      if (!result.ok) {
        _lastMessage = result.message;
        _notify();
        await _logRecorder.record(
          category: OperationLogCategory.mcp,
          action: tr('克隆 MCP 仓库', 'Clone MCP repository'),
          target: server.name,
          ok: false,
          message: result.message,
          durationMs: sw.elapsedMilliseconds,
        );
        return (ok: false, message: result.message);
      }

      final root = McpPaths.serversRoot;
      final localPath =
          result.localPath ??
          server.localPath ??
          (root == null ? null : p.join(root, server.id));
      final next = [..._servers];
      final updatedServer = server.copyWith(localPath: localPath);
      next[index] = updatedServer;
      _setServers(next);
      await _persist(scheduleRemote: false);
      await _refreshGitManagedFlags();

      var message = result.message;
      if (localPath != null && localPath.isNotEmpty) {
        final postPull = await McpRepoPostPull.apply(localPath: localPath);
        message = McpRepoService.joinMessages([result.message, postPull.message]);
        if (!postPull.ok) {
          _lastMessage = message;
          _notify();
          await _logRecorder.record(
            category: OperationLogCategory.mcp,
            action: tr('克隆 MCP 仓库', 'Clone MCP repository'),
            target: server.name,
            ok: false,
            message: message,
            durationMs: sw.elapsedMilliseconds,
          );
          return (ok: false, message: message);
        }
      }

      if (updatedServer.shouldAutoStartByHub && !isNeedsClone(updatedServer)) {
        await _processManager.start(updatedServer);
      }

      _lastMessage = message;
      _notify();
      await _logRecorder.record(
        category: OperationLogCategory.mcp,
        action: tr('克隆 MCP 仓库', 'Clone MCP repository'),
        target: server.name,
        ok: true,
        message: message,
        durationMs: sw.elapsedMilliseconds,
      );
      await refreshClientStatus();
      return (ok: true, message: message);
    });
  }

  Future<({bool ok, String message, int cloned, int failed})>
  cloneMissingRepos() {
    return _withCatalogLock(() async {
      await _refreshGitManagedFlags();
      final missingIds = [
        for (final server in _servers)
          if (isNeedsClone(server)) server.id,
      ];
      if (missingIds.isEmpty) {
        final msg = tr(
          '没有待克隆的 Git MCP 仓库',
          'No missing Git MCP repositories to clone',
        );
        _lastMessage = msg;
        _notify();
        return (ok: true, message: msg, cloned: 0, failed: 0);
      }

      var cloned = 0;
      var failed = 0;
      for (final id in missingIds) {
        final res = await cloneServer(id);
        if (res.ok) {
          cloned++;
        } else {
          failed++;
        }
      }
      final msg = failed == 0
          ? tr('已克隆 $cloned 个缺失的 MCP 仓库', 'Cloned $cloned missing MCP repositories')
          : tr(
              '克隆完成：成功 $cloned 个，失败 $failed 个',
              'Clone finished: $cloned succeeded, $failed failed',
            );
      _lastMessage = msg;
      _notify();
      return (ok: failed == 0, message: msg, cloned: cloned, failed: failed);
    });
  }

  Future<void> editServer(McpServerEntry updated) async {
    final outcome = await _withCatalogLock(() async {
      final index = _servers.indexWhere((s) => s.id == updated.id);
      if (index < 0) {
        throw StateError(
          tr('未找到 MCP：${updated.id}', 'MCP not found: ${updated.id}'),
        );
      }
      final prev = _servers[index];
      if (prev.builtIn) {
        throw StateError(tr('内置 hubMCP 不支持编辑', 'Built-in hubMCP cannot be edited'));
      }
      final trimmedCmd = updated.command?.trim();
      final resolvedCmd =
          (trimmedCmd == null || trimmedCmd.isEmpty) ? null : trimmedCmd;
      final trimmedCwd = updated.cwd?.trim();
      final resolvedCwd =
          (trimmedCwd == null || trimmedCwd.isEmpty) ? null : trimmedCwd;
      final trimmedUrl = updated.url?.trim();
      final resolvedUrl =
          (trimmedUrl == null || trimmedUrl.isEmpty) ? null : trimmedUrl;
      final trimmedNotes = updated.notes?.trim();
      final resolvedNotes =
          (trimmedNotes == null || trimmedNotes.isEmpty) ? null : trimmedNotes;
      final trimmedRepo = updated.repoUrl?.trim();
      final resolvedRepo =
          (trimmedRepo == null || trimmedRepo.isEmpty) ? null : trimmedRepo;

      final normalized = McpServerEntry(
        id: prev.id,
        name: updated.name.trim().isEmpty ? prev.name : updated.name.trim(),
        transport: updated.transport,
        repoUrl: resolvedRepo,
        localPath: updated.localPath ?? prev.localPath,
        command: resolvedCmd,
        args: List<String>.from(updated.args),
        env: Map<String, String>.from(updated.env),
        envNames: List<String>.from(updated.envNames),
        cwd: resolvedCwd,
        url: resolvedUrl,
        enabled: updated.enabled,
        autoStart: updated.autoStart,
        builtIn: prev.builtIn,
        notes: resolvedNotes,
        updatedAt: DateTime.now().millisecondsSinceEpoch,
      );

      final execChanged =
          prev.transport != normalized.transport ||
          prev.command != normalized.command ||
          !listEquals(prev.args, normalized.args) ||
          prev.cwd != normalized.cwd ||
          !mapEquals(prev.env, normalized.env) ||
          prev.url != normalized.url;

      final next = [..._servers];
      next[index] = normalized;
      _setServers(next);
      await _persist();
      await _refreshGitManagedFlags();
      return (prev: prev, next: normalized, execChanged: execChanged);
    });

    final prev = outcome.prev;
    final normalized = outcome.next;
    final status = _processManager.stateFor(prev.id).status;
    final wasRunning =
        status == McpProcessStatus.running ||
        status == McpProcessStatus.starting;
    if (wasRunning) {
      if (!normalized.shouldAutoStartByHub || isNeedsClone(normalized)) {
        await _processManager.stop(prev.id);
      } else if (outcome.execChanged) {
        await _processManager.start(normalized);
      }
    } else if (normalized.shouldAutoStartByHub &&
        !isNeedsClone(normalized) &&
        (!prev.enabled ||
            (status == McpProcessStatus.error && outcome.execChanged))) {
      await _processManager.start(normalized);
    }

    _lastMessage = tr('已更新 ${normalized.name}', 'Updated ${normalized.name}');
    _notify();
    await _logRecorder.record(
      category: OperationLogCategory.mcp,
      action: tr('编辑 MCP', 'Edit MCP'),
      target: normalized.name,
      ok: true,
      message: _lastMessage!,
    );
    await refreshClientStatus();
  }

  /// 应用退出前优雅停止轮询、内置 hubMCP 与所有托管子进程树。
  Future<void> shutdown() async {
    if (_shuttingDown) return;
    _shuttingDown = true;
    webDavSync.stopPolling();
    await Future.wait([hubMcpHost.stop(), _processManager.stopAll()]);
  }

  Future<void> _persist({bool scheduleRemote = true}) async {
    await _catalogStore.save(_servers);
    if (scheduleRemote) webDavSync.schedulePush();
    if (!_loading) {
      changeDiff.scheduleUncommittedBadgeRefresh();
    }
  }

  String _slug(String name) {
    final cleaned = RepoName.slug(name);
    if (cleaned.isNotEmpty) return cleaned;
    return 'mcp-${_uuid.v4().substring(0, 8)}';
  }

  @override
  void dispose() {
    _disposed = true;
    _processManager.onStateChanged = null;
    if (_ownsOperationLogs) operationLogs.dispose();
    hubMcpHost.removeListener(_onHostChanged);
    skillSync.removeListener(_onSkillSyncChanged);
    hubMcpHost.dispose();
    webDavSync.dispose();
    skillSync.dispose();
    antigravityPlugins.dispose();
    hubConfiguration.dispose();
    autoConfigBackup.dispose();
    changeDiff.dispose();
    syncAttempts.dispose();
    unawaited(_processManager.dispose());
    super.dispose();
  }
}

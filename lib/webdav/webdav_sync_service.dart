import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:webdav_client/webdav_client.dart';

import '../common/app_locale.dart';
import '../common/package_time.dart';
import '../common/sync_progress.dart';
import '../features/sync_status/sync_status.dart';
import 'catalog_merge.dart';
import 'catalog_sync_base_store.dart';
import 'catalog_sync_document.dart';
import 'catalog_zip_codec.dart';
import 'package_version_store.dart';
import 'webdav_config.dart';
import 'webdav_zip_paths.dart';
import 'webdav_zip_transfer.dart';

enum CatalogSyncStatus { idle, syncing, success, error }

/// 以固定名 `catalog.zip` 覆盖上传/下载 MCP 清单。
class WebDavSyncService extends ChangeNotifier {
  WebDavSyncService({
    required this._loadConfig,
    required this._loadLocalDocument,
    required this._applyDocument,
    CatalogSyncBaseStore? baseStore,
    CatalogZipCodec? catalogZip,
    WebDavZipTransfer? zipTransfer,
    PackageVersionStore? versionStore,
    this._attemptStore,
    this.onAutoSyncLogged,
  }) : _baseStore = baseStore ?? CatalogSyncBaseStore(),
       _catalogZip = catalogZip ?? CatalogZipCodec(),
       _zipTransfer = zipTransfer ?? WebDavZipTransfer(),
       _versionStore = versionStore ?? PackageVersionStore();

  final Future<WebDavConfig> Function() _loadConfig;
  final Future<CatalogSyncDocument> Function() _loadLocalDocument;
  final Future<void> Function(CatalogSyncDocument doc) _applyDocument;
  final CatalogSyncBaseStore _baseStore;
  final CatalogZipCodec _catalogZip;
  final WebDavZipTransfer _zipTransfer;
  final PackageVersionStore _versionStore;
  final LastSyncAttemptStore? _attemptStore;
  final void Function({
    required String action,
    required bool ok,
    required String message,
    required bool dataChanged,
    Duration? duration,
    String? error,
  })? onAutoSyncLogged;

  CatalogSyncStatus status = CatalogSyncStatus.idle;
  String? lastError;
  DateTime? lastSyncedAt;
  DateTime? catalogUploadedAt;
  SyncProgress? progress;
  String? lastAction;

  Timer? _debounceTimer;
  Timer? _pollTimer;
  bool _inFlight = false;
  Map<String, int> _tombstones = {};

  Map<String, int> get tombstones => Map.unmodifiable(_tombstones);

  void setTombstones(Map<String, int> value) {
    _tombstones = Map<String, int>.from(value);
  }

  void rememberTombstone(String id) {
    _tombstones[id] = DateTime.now().millisecondsSinceEpoch;
  }

  Client? _client(WebDavConfig config) => _zipTransfer.clientFor(config);

  void hydrateCatalogUploadedAt(DateTime? value) {
    catalogUploadedAt = value;
  }

  Future<void> seedCatalogUploadedAtIfMissing() async {
    if (catalogUploadedAt != null) return;
    final base = await _baseStore.load();
    catalogUploadedAt = dateTimeFromEpochMs(base.updatedAt);
  }

  Future<DateTime?> peekCatalogUploadedAt() async {
    final config = await _loadConfig();
    final client = _client(config);
    if (client == null || !config.enabled || !config.isConfigured) {
      return null;
    }
    return _zipTransfer.readRemoteModifiedAt(
      client: client,
      remotePath: WebDavZipPaths.catalogZip(config),
    );
  }

  Future<bool> testConnection([WebDavConfig? override]) async {
    final config = override ?? await _loadConfig();
    final client = _client(config);
    if (client == null) return false;
    try {
      await client.ping();
      return true;
    } catch (error) {
      debugPrint('WebDAV ping failed: $error');
      return false;
    }
  }

  void schedulePush() {
    unawaited(() async {
      final config = await _loadConfig();
      if (!config.enabled || !config.autoSync || !config.isConfigured) return;
      _debounceTimer?.cancel();
      _debounceTimer = Timer(
        Duration(seconds: config.pushDebounceSeconds),
        // Always three-way merge before uploading so unseen remote changes from
        // another machine are never overwritten blindly.
        () => unawaited(mergeNow(automatic: true)),
      );
    }());
  }

  Future<void> startPolling() async {
    _pollTimer?.cancel();
    final config = await _loadConfig();
    if (!config.enabled || !config.autoPull || !config.isConfigured) return;
    _pollTimer = Timer.periodic(
      Duration(seconds: config.pollIntervalSeconds),
      (_) => unawaited(mergeNow(automatic: true)),
    );
  }

  void stopPolling() {
    _pollTimer?.cancel();
    _pollTimer = null;
  }

  /// 合并远端清单后再覆盖上传压缩包。
  Future<void> syncNow() async {
    await mergeNow();
    await pushNow();
  }

  Future<void> pushNow({bool automatic = false}) async {
    if (_inFlight) return;
    final config = await _loadConfig();
    if (!config.enabled || !config.isConfigured) return;
    final client = _client(config);
    if (client == null) return;

    _inFlight = true;
    final sw = Stopwatch()..start();
    lastAction = tr('上传', 'Upload');
    progress = SyncProgress(
      label: tr('正在打包 MCP 清单', 'Packaging MCP catalog'),
      current: 0,
      total: 2,
    );
    _setStatus(CatalogSyncStatus.syncing);
    try {
      final local = await _loadLocalDocument();
      final doc = CatalogSyncDocument(
        servers: local.servers,
        updatedAt: DateTime.now().millisecondsSinceEpoch,
        tombstones: {...local.tombstones, ..._tombstones},
      );
      progress = SyncProgress(
        label: tr('正在上传压缩包', 'Uploading archive'),
        current: 1,
        total: 2,
      );
      notifyListeners();
      await _writeCatalogZip(client, config, doc);
      await _baseStore.save(doc);
      _tombstones = Map<String, int>.from(doc.tombstones);
      await _rememberCatalogUploadedAt(
        dateTimeFromEpochMs(doc.updatedAt) ?? DateTime.now(),
      );
      lastError = null;
      progress = SyncProgress(
        label: tr('上传完成', 'Upload complete'),
        current: 2,
        total: 2,
      );
      await _rememberAttempt(
        ok: true,
        shouldRecord: shouldRecordWebDavAttempt(
          ok: true,
          isWebDavActivity: true,
          automatic: automatic,
          noOpSuccess: false,
          dataChanged: true,
        ),
      );
      _setStatus(CatalogSyncStatus.success);
      if (automatic) {
        onAutoSyncLogged?.call(
          action: tr('自动上传 MCP 清单', 'Auto upload MCP catalog'),
          ok: true,
          message: tr(
            '后台防抖自动上传成功（共 ${doc.servers.length} 个 MCP）',
            'Background debounced auto upload succeeded (${doc.servers.length} MCPs)',
          ),
          dataChanged: true,
          duration: sw.elapsed,
        );
      }
    } catch (error) {
      lastError = '$error';
      await _rememberAttempt(ok: false, shouldRecord: true);
      _setStatus(CatalogSyncStatus.error);
      debugPrint('WebDAV push failed: $error');
      if (automatic) {
        onAutoSyncLogged?.call(
          action: tr('自动上传 MCP 清单', 'Auto upload MCP catalog'),
          ok: false,
          message: tr('后台自动上传失败：$error', 'Background auto upload failed: $error'),
          dataChanged: false,
          duration: sw.elapsed,
          error: '$error',
        );
      }
    } finally {
      progress = null;
      _inFlight = false;
      notifyListeners();
    }
  }

  /// 用远端压缩包覆盖本机清单（不合并）。
  Future<void> pullNow() async {
    await _pullRemote(merge: false);
  }

  /// 下载压缩包后与本机做三路合并。
  Future<void> mergeNow({bool automatic = false}) async {
    await _pullRemote(merge: true, automatic: automatic);
  }

  Future<void> _pullRemote({
    required bool merge,
    bool automatic = false,
  }) async {
    if (_inFlight) return;
    final config = await _loadConfig();
    if (!config.enabled || !config.isConfigured) return;
    final client = _client(config);
    if (client == null) return;

    _inFlight = true;
    final sw = Stopwatch()..start();
    lastAction = merge ? tr('合并', 'Merge') : tr('下载', 'Download');
    progress = SyncProgress(
      label: merge
          ? tr('正在下载并合并 MCP 清单', 'Downloading and merging MCP catalog')
          : tr('正在下载 MCP 清单', 'Downloading MCP catalog'),
      current: 0,
      total: 3,
    );
    _setStatus(CatalogSyncStatus.syncing);
    try {
      final remote = await _readRemoteCatalog(client, config);
      if (!merge && remote == null) {
        lastError = null;
        progress = SyncProgress(
          label: tr('远端暂无清单', 'No remote catalog'),
          current: 3,
          total: 3,
        );
        _setStatus(CatalogSyncStatus.success);
        return;
      }
      final remoteDoc = remote ?? CatalogSyncDocument.empty;
      progress = SyncProgress(
        label: merge
            ? tr('正在合并清单', 'Merging catalog')
            : tr('正在覆盖本机清单', 'Replacing local catalog'),
        current: 1,
        total: 3,
      );
      notifyListeners();
      final localRaw = await _loadLocalDocument();
      final local = localRaw.copyWith(
        tombstones: {...localRaw.tombstones, ..._tombstones},
      );
      final CatalogSyncDocument next;
      if (merge) {
        final base = await _baseStore.load();
        next = CatalogMerge.merge(local: local, remote: remoteDoc, base: base);
      } else {
        next = remoteDoc;
      }
      progress = SyncProgress(
        label: tr('正在写入本地', 'Writing locally'),
        current: 2,
        total: 3,
      );
      notifyListeners();
      await _applyDocument(next);
      _tombstones = Map<String, int>.from(next.tombstones);
      if (merge && !_sameDoc(next, remoteDoc)) {
        await _writeCatalogZip(client, config, next);
      }
      await _baseStore.save(next);
      await _rememberCatalogUploadedAt(
        dateTimeFromEpochMs(remoteDoc.updatedAt) ??
            await _zipTransfer.readRemoteModifiedAt(
              client: client,
              remotePath: WebDavZipPaths.catalogZip(config),
            ),
      );
      lastError = null;
      progress = SyncProgress(
        label: merge ? tr('合并完成', 'Merge complete') : tr('下载完成', 'Download complete'),
        current: 3,
        total: 3,
      );
      final dataChanged =
          !_sameDoc(next, local) || (merge && !_sameDoc(next, remoteDoc));
      await _rememberAttempt(
        ok: true,
        shouldRecord: shouldRecordWebDavAttempt(
          ok: true,
          isWebDavActivity: true,
          automatic: automatic,
          noOpSuccess: false,
          dataChanged: dataChanged,
        ),
      );
      _setStatus(CatalogSyncStatus.success);
      if (automatic && dataChanged) {
        onAutoSyncLogged?.call(
          action: tr('自动合并 MCP 清单', 'Auto merge MCP catalog'),
          ok: true,
          message: tr(
            '后台轮询合并完成并检测到变更（当前共 ${next.servers.length} 个 MCP）',
            'Background polling merge detected changes (${next.servers.length} MCPs)',
          ),
          dataChanged: true,
          duration: sw.elapsed,
        );
      }
    } catch (error) {
      lastError = '$error';
      await _rememberAttempt(ok: false, shouldRecord: true);
      _setStatus(CatalogSyncStatus.error);
      debugPrint('WebDAV pull failed: $error');
      if (automatic) {
        onAutoSyncLogged?.call(
          action: tr('自动合并 MCP 清单', 'Auto merge MCP catalog'),
          ok: false,
          message: tr('后台自动合并失败：$error', 'Background auto merge failed: $error'),
          dataChanged: false,
          duration: sw.elapsed,
          error: '$error',
        );
      }
    } finally {
      progress = null;
      _inFlight = false;
      notifyListeners();
    }
  }

  Future<void> _rememberAttempt({
    required bool ok,
    required bool shouldRecord,
  }) async {
    if (!shouldRecord) return;
    final now = DateTime.now();
    if (ok) lastSyncedAt = now;
    await _attemptStore?.record(LastSyncAttemptKeys.catalog, ok: ok, at: now);
  }

  Future<void> _rememberCatalogUploadedAt(DateTime? time) async {
    if (time == null) return;
    catalogUploadedAt = time;
    await _versionStore.save(PackageVersionStore.catalogKey, time);
  }

  bool _sameDoc(CatalogSyncDocument a, CatalogSyncDocument b) {
    return jsonEncode(a.toJson()) == jsonEncode(b.toJson());
  }

  Future<void> _writeCatalogZip(
    Client client,
    WebDavConfig config,
    CatalogSyncDocument doc,
  ) async {
    final tmp = await _zipTransfer.createTempFile('mcp_hub_catalog', '.zip');
    try {
      await _catalogZip.writeDocument(doc: doc, zipPath: tmp.path);
      await _zipTransfer.uploadFile(
        client: client,
        localPath: tmp.path,
        remotePath: WebDavZipPaths.catalogZip(config),
      );
    } finally {
      try {
        if (await tmp.exists()) await tmp.delete();
      } catch (_) {}
    }
  }

  Future<CatalogSyncDocument?> _readRemoteCatalog(
    Client client,
    WebDavConfig config,
  ) async {
    final zipPath = WebDavZipPaths.catalogZip(config);
    final bytes = await _zipTransfer.downloadBytes(
      client: client,
      remotePath: zipPath,
    );
    if (bytes != null) {
      return _catalogZip.decodeBytes(bytes);
    }

    final legacy = await _readLegacyJson(
      client,
      WebDavZipPaths.legacyCatalogJson(config),
    );
    if (legacy != null) {
      debugPrint('已从旧 catalog.json 读取清单，下次上传将改为 catalog.zip');
    }
    return legacy;
  }

  Future<CatalogSyncDocument?> _readLegacyJson(
    Client client,
    String path,
  ) async {
    try {
      final data = await client.read(path);
      return _decodeCatalogJson(data);
    } catch (error) {
      final message = error.toString().toLowerCase();
      if (message.contains('404') ||
          message.contains('not found') ||
          message.contains('no such file')) {
        return null;
      }
      rethrow;
    }
  }

  CatalogSyncDocument? _decodeCatalogJson(List<int> data) {
    final decoded = jsonDecode(utf8.decode(data));
    if (decoded is Map<String, dynamic>) {
      return CatalogSyncDocument.fromJson(decoded);
    }
    if (decoded is Map) {
      return CatalogSyncDocument.fromJson(
        decoded.map((k, v) => MapEntry(k.toString(), v)),
      );
    }
    return null;
  }

  void _setStatus(CatalogSyncStatus value) {
    status = value;
    notifyListeners();
  }

  @override
  void dispose() {
    _debounceTimer?.cancel();
    stopPolling();
    super.dispose();
  }
}

import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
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
import 'package_sync_state_store.dart';
import 'package_version_store.dart';
import 'upload_size_warnings.dart';
import 'webdav_config.dart';
import 'webdav_zip_paths.dart';
import 'webdav_zip_transfer.dart';

enum CatalogSyncStatus { idle, syncing, success, error }

/// 以固定名 `catalog.zip` 覆盖上传/下载 MCP 清单。
class WebDavSyncService extends ChangeNotifier {
  static const int maxConflictRetries = 2;

  WebDavSyncService({
    required this._loadConfig,
    required this._loadLocalDocument,
    required this._applyDocument,
    CatalogSyncBaseStore? baseStore,
    CatalogZipCodec? catalogZip,
    WebDavZipTransfer? zipTransfer,
    PackageVersionStore? versionStore,
    PackageSyncStateStore? syncStateStore,
    this._attemptStore,
    this.isExternalSyncBusy,
    this.onAutoSyncLogged,
    this.readCatalogVersion,
    this.runWithCatalogLock,
  }) : _baseStore = baseStore ?? CatalogSyncBaseStore(),
       _catalogZip = catalogZip ?? CatalogZipCodec(),
       _zipTransfer = zipTransfer ?? WebDavZipTransfer(),
       _versionStore = versionStore ?? PackageVersionStore(),
       _syncStateStore = syncStateStore ?? PackageSyncStateStore();

  final Future<WebDavConfig> Function() _loadConfig;
  final Future<CatalogSyncDocument> Function() _loadLocalDocument;
  final Future<void> Function(CatalogSyncDocument doc) _applyDocument;
  final CatalogSyncBaseStore _baseStore;
  final CatalogZipCodec _catalogZip;
  final WebDavZipTransfer _zipTransfer;
  final PackageVersionStore _versionStore;
  final PackageSyncStateStore _syncStateStore;
  final LastSyncAttemptStore? _attemptStore;
  final bool Function()? isExternalSyncBusy;
  final void Function({
    required String action,
    required bool ok,
    required String message,
    required bool dataChanged,
    Duration? duration,
    String? error,
  })?
  onAutoSyncLogged;
  final int Function()? readCatalogVersion;
  final Future<T> Function<T>(Future<T> Function() action)? runWithCatalogLock;

  CatalogSyncStatus status = CatalogSyncStatus.idle;
  String? lastError;
  DateTime? lastSyncedAt;
  DateTime? catalogUploadedAt;
  SyncProgress? progress;
  SyncCancellationToken? _activeCancellationToken;
  SyncCancellationToken? get activeCancellationToken => _activeCancellationToken;
  String? lastAction;
  bool lastOpSkipped = false;

  Timer? _debounceTimer;
  Timer? _pollTimer;
  bool _inFlight = false;
  Completer<void>? _activeOp;
  bool _currentPullAutomatic = false;
  bool _disposed = false;
  bool _pendingAutoSync = false;
  Map<String, int> _tombstones = {};

  void _notify() {
    if (!_disposed) {
      notifyListeners();
    }
  }

  Future<T> _withCatalogLock<T>(Future<T> Function() action) {
    final runner = runWithCatalogLock;
    if (runner != null) return runner(action);
    return action();
  }

  bool get isAutomaticPullInFlight => _currentPullAutomatic;

  Map<String, int> get tombstones => Map.unmodifiable(_tombstones);

  void setTombstones(Map<String, int> value) {
    _tombstones = Map<String, int>.from(value);
  }

  Future<void> loadPendingTombstones() async {
    final pending = await _baseStore.loadPendingTombstones();
    for (final entry in pending.entries) {
      final prev = _tombstones[entry.key] ?? 0;
      if (entry.value > prev) {
        _tombstones[entry.key] = entry.value;
      }
    }
  }

  void rememberTombstone(String id) {
    _tombstones[id] = DateTime.now().millisecondsSinceEpoch;
    unawaited(_baseStore.savePendingTombstones(_tombstones));
  }

  Future<void> rememberTombstoneAndPersist(String id) async {
    _tombstones[id] = DateTime.now().millisecondsSinceEpoch;
    await _baseStore.savePendingTombstones(_tombstones);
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
    if (_disposed) return;
    unawaited(() async {
      final config = await _loadConfig();
      if (_disposed ||
          !config.enabled ||
          !config.autoSync ||
          !config.isConfigured) {
        return;
      }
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
    if (_disposed) return;
    final config = await _loadConfig();
    if (_disposed ||
        !config.enabled ||
        !config.autoPull ||
        !config.isConfigured) {
      return;
    }
    _pollTimer = Timer.periodic(
      Duration(seconds: config.pollIntervalSeconds),
      (_) => unawaited(mergeNow(automatic: true)),
    );
  }

  void stopPolling() {
    _pollTimer?.cancel();
    _pollTimer = null;
  }

  /// 在单次 `_inFlight` 锁内完成远端合并与条件上传，不在合并与上传之间释放锁。
  Future<void> syncNow({bool force = false}) async {
    await _pullRemote(merge: true, automatic: false, force: force);
  }

  Future<void> pushNow({
    bool automatic = false,
    bool force = false,
    bool skipEmpty = false,
  }) async {
    if (_disposed) return;
    if (automatic) {
      if (_inFlight || (isExternalSyncBusy?.call() ?? false)) {
        _pendingAutoSync = true;
        return;
      }
    } else {
      while (_inFlight || _activeOp != null) {
        final active = _activeOp;
        if (active == null) break;
        await active.future;
      }
      if (_disposed) return;
    }

    final op = Completer<void>();
    _activeOp = op;
    _inFlight = true;
    final token = SyncCancellationToken.current ?? SyncCancellationToken();
    _activeCancellationToken = token;
    var shouldRerunAuto = false;
    try {
      token.throwIfCancelled();
      final config = await _loadConfig();
      if (_disposed || !config.enabled || !config.isConfigured) return;
      final client = _client(config);
      if (client == null) return;

      final warnings = UploadSizeWarnings();
      lastOpSkipped = false;
      final sw = Stopwatch()..start();
      lastAction = tr('上传', 'Upload');
      progress = SyncProgress(
        label: tr('正在检查 MCP 清单变更', 'Checking MCP catalog changes'),
        current: 0,
        total: 2,
        cancellationToken: token,
      );
      _setStatus(CatalogSyncStatus.syncing);
      try {
        token.throwIfCancelled();
        final initial = await _withCatalogLock(() async {
          final v = readCatalogVersion?.call();
          final raw = await _loadLocalDocument();
          return (version: v, raw: raw);
        });
        token.throwIfCancelled();
        final local = initial.raw;
        final sentTombstones = _mergeTombstonesMax(local.tombstones, _tombstones);
        if (skipEmpty && local.servers.isEmpty && sentTombstones.isEmpty) {
          lastOpSkipped = true;
          lastError = null;
          _setStatus(CatalogSyncStatus.success);
          return;
        }
        final doc = CatalogSyncDocument(
          servers: local.servers,
          updatedAt: DateTime.now().millisecondsSinceEpoch,
          tombstones: sentTombstones,
        );
        final scope = PackageSyncStateStore.scopeFor(config);
        final localHash = _catalogContentHash(doc);
        final zipRemote = WebDavZipPaths.catalogZip(config);
        final remoteStat = await _safeReadRemoteStat(client, zipRemote);
        token.throwIfCancelled();
        final stillSameVersion =
            initial.version == null ||
            readCatalogVersion?.call() == initial.version;
        if (!force && stillSameVersion) {
          final saved = _syncStateStore.get(PackageVersionStore.catalogKey);
          if (saved != null &&
              saved.configScope == scope &&
              saved.lastUploadedHash == localHash &&
              saved.remoteFingerprint != null &&
              remoteStat?.fingerprint != null &&
              remoteStat!.fingerprint == saved.remoteFingerprint) {
            lastOpSkipped = true;
            lastError = null;
            progress = SyncProgress(
              label: tr(
                'MCP 清单无变动，已跳过上传',
                'MCP catalog unchanged; upload skipped',
              ),
              current: 2,
              total: 2,
              cancellationToken: token,
            );
            await _rememberAttempt(
              ok: true,
              shouldRecord: shouldRecordWebDavAttempt(
                ok: true,
                isWebDavActivity: true,
                automatic: automatic,
                noOpSuccess: true,
                dataChanged: false,
              ),
            );
            _setStatus(CatalogSyncStatus.success);
            return;
          }
        }

        progress = SyncProgress(
          label: tr('正在上传压缩包', 'Uploading archive'),
          current: 1,
          total: 2,
          cancellationToken: token,
        );
        _notify();
        final writeResult = await warnings.run(() => _writeCatalogWithConflictRetry(
          client: client,
          config: config,
          initialDoc: doc,
          initialRemoteStat: remoteStat,
          allowSkipIfMatchesRemote: false,
          cancellationToken: token,
        ));
        final finalDoc = writeResult.doc;
        final afterStat = writeResult.stat;
        await _baseStore.save(finalDoc);

        final effectiveSentTombstones = _mergeTombstonesMax(
          sentTombstones,
          finalDoc.tombstones,
        );
        final remainingBeforeSave = <String, int>{};
        for (final entry in _tombstones.entries) {
          final sentTs = effectiveSentTombstones[entry.key];
          if (sentTs == null || entry.value > sentTs) {
            remainingBeforeSave[entry.key] = entry.value;
          }
        }
        await _baseStore.savePendingTombstones(remainingBeforeSave);
        final mergedTombstones = Map<String, int>.from(finalDoc.tombstones);
        var hasNewerPending = remainingBeforeSave.isNotEmpty;
        for (final entry in _tombstones.entries) {
          final sentTs = effectiveSentTombstones[entry.key];
          if (sentTs == null || entry.value > sentTs) {
            hasNewerPending = true;
          }
          final prev = mergedTombstones[entry.key] ?? 0;
          if (entry.value > prev) {
            mergedTombstones[entry.key] = entry.value;
          }
        }
        _tombstones = mergedTombstones;
        if (hasNewerPending && config.autoSync) {
          _pendingAutoSync = true;
        }
        final finalHash = _catalogContentHash(finalDoc);
        await _syncStateStore.save(
          PackageVersionStore.catalogKey,
          PackageSyncState(
            configScope: scope,
            lastUploadedHash: finalHash,
            remoteFingerprint: afterStat?.fingerprint,
            localCacheHash: finalHash,
          ),
        );
        await _rememberCatalogUploadedAt(
          dateTimeFromEpochMs(finalDoc.updatedAt) ?? DateTime.now(),
        );
        lastError = null;
        progress = SyncProgress(
          label: tr('上传完成', 'Upload complete'),
          current: 2,
          total: 2,
          cancellationToken: token,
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
            message: warnings.prependTo(tr(
              '后台防抖自动上传成功（共 ${finalDoc.servers.length} 个 MCP）',
              'Background debounced auto upload succeeded (${finalDoc.servers.length} MCPs)',
            )),
            dataChanged: true,
            duration: sw.elapsed,
          );
        }
      } on SyncCancelledException catch (error) {
        lastError = null;
        lastAction = error.message;
        _setStatus(CatalogSyncStatus.idle);
      } catch (error) {
        lastError = '$error';
        await _rememberAttempt(ok: false, shouldRecord: true);
        _setStatus(CatalogSyncStatus.error);
        debugPrint('WebDAV push failed: $error');
        if (automatic) {
          onAutoSyncLogged?.call(
            action: tr('自动上传 MCP 清单', 'Auto upload MCP catalog'),
            ok: false,
            message: warnings.prependTo(tr(
              '后台自动上传失败：$error',
              'Background auto upload failed: $error',
            )),
            dataChanged: false,
            duration: sw.elapsed,
            error: '$error',
          );
        }
      }
    } on SyncCancelledException {
      lastError = null;
      _setStatus(CatalogSyncStatus.idle);
    } finally {
      shouldRerunAuto =
          _pendingAutoSync &&
          !_disposed &&
          status == CatalogSyncStatus.success &&
          !(isExternalSyncBusy?.call() ?? false);
      if (shouldRerunAuto) {
        _pendingAutoSync = false;
      }
      _activeCancellationToken = null;
      progress = null;
      _inFlight = false;
      _activeOp = null;
      if (!op.isCompleted) op.complete();
      _notify();
    }
    if (shouldRerunAuto) {
      unawaited(mergeNow(automatic: true));
    }
  }

  /// 用远端压缩包覆盖本机清单（不合并）。
  Future<void> pullNow({bool force = false}) async {
    await _pullRemote(merge: false, force: force);
  }

  /// 下载压缩包后与本机做三路合并。
  Future<void> mergeNow({bool automatic = false, bool force = false}) async {
    await _pullRemote(merge: true, automatic: automatic, force: force);
  }

  Future<void> _pullRemote({
    required bool merge,
    bool automatic = false,
    bool force = false,
  }) async {
    if (_disposed) return;
    if (automatic) {
      if (_inFlight || (isExternalSyncBusy?.call() ?? false)) {
        _pendingAutoSync = true;
        return;
      }
    } else {
      while (_inFlight || _activeOp != null) {
        final active = _activeOp;
        if (active == null) break;
        await active.future;
      }
      if (_disposed) return;
    }

    final op = Completer<void>();
    _activeOp = op;
    _inFlight = true;
    _currentPullAutomatic = automatic;
    final token = SyncCancellationToken.current ?? SyncCancellationToken();
    _activeCancellationToken = token;
    var shouldRerunAuto = false;
    try {
      token.throwIfCancelled();
      final config = await _loadConfig();
      if (_disposed || !config.enabled || !config.isConfigured) return;
      final client = _client(config);
      if (client == null) return;

      final warnings = UploadSizeWarnings();
      lastOpSkipped = false;
      final sw = Stopwatch()..start();
      lastAction = merge ? tr('合并', 'Merge') : tr('下载', 'Download');
      progress = SyncProgress(
        label: merge
            ? tr('正在检查并合并 MCP 清单', 'Checking and merging MCP catalog')
            : tr('正在检查并下载 MCP 清单', 'Checking and downloading MCP catalog'),
        current: 0,
        total: 3,
        cancellationToken: token,
      );
      _setStatus(CatalogSyncStatus.syncing);
      try {
        token.throwIfCancelled();
        final zipRemote = WebDavZipPaths.catalogZip(config);
        final scope = PackageSyncStateStore.scopeFor(config);
        final remoteStat = await _safeReadRemoteStat(client, zipRemote);
        token.throwIfCancelled();
        final initial = await _withCatalogLock(() async {
          final v = readCatalogVersion?.call();
          final raw = await _loadLocalDocument();
          return (version: v, raw: raw);
        });
        final versionBefore = initial.version;
        final localRaw = initial.raw;
        final usedTombstones = _mergeTombstonesMax(
          localRaw.tombstones,
          _tombstones,
        );
        final local = localRaw.copyWith(tombstones: usedTombstones);
        final localHash = _catalogContentHash(local);
        final saved = _syncStateStore.get(PackageVersionStore.catalogKey);

        final stillSameVersionBeforeDownload =
            versionBefore == null ||
            readCatalogVersion?.call() == versionBefore;
        if (!force &&
            stillSameVersionBeforeDownload &&
            remoteStat?.fingerprint != null &&
            saved != null &&
            saved.configScope == scope &&
            saved.remoteFingerprint == remoteStat!.fingerprint) {
          final canSkipMerge = merge && saved.lastUploadedHash == localHash;
          final canSkipPull =
              !merge &&
              (saved.localCacheHash == localHash ||
                  saved.lastUploadedHash == localHash) &&
              local.servers.isNotEmpty;
          if (canSkipMerge || canSkipPull) {
            lastOpSkipped = true;
            lastError = null;
            if (remoteStat.modifiedAt != null) {
              await _rememberCatalogUploadedAt(remoteStat.modifiedAt);
            }
            progress = SyncProgress(
              label: tr('MCP 清单无变动，已跳过', 'MCP catalog unchanged; skipped'),
              current: 3,
              total: 3,
              cancellationToken: token,
            );
            await _rememberAttempt(
              ok: true,
              shouldRecord: shouldRecordWebDavAttempt(
                ok: true,
                isWebDavActivity: true,
                automatic: automatic,
                noOpSuccess: true,
                dataChanged: false,
              ),
            );
            _setStatus(CatalogSyncStatus.success);
            return;
          }
        }

        final remote = await _readRemoteCatalog(client, config);
        token.throwIfCancelled();
        if (!merge && remote == null) {
          lastError = null;
          progress = SyncProgress(
            label: tr('远端暂无清单', 'No remote catalog'),
            current: 3,
            total: 3,
            cancellationToken: token,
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
          cancellationToken: token,
        );
        _notify();

        final applied = await _withCatalogLock(() async {
          token.throwIfCancelled();
          final currentVersion = readCatalogVersion?.call();
          final localMutatedDuringPull =
              versionBefore != null &&
              currentVersion != null &&
              currentVersion != versionBefore;
          var effectiveLocal = local;
          var effectiveUsedTombstones = usedTombstones;
          if (localMutatedDuringPull) {
            final freshRaw = await _loadLocalDocument();
            effectiveUsedTombstones = _mergeTombstonesMax(
              freshRaw.tombstones,
              _tombstones,
            );
            effectiveLocal = freshRaw.copyWith(
              tombstones: effectiveUsedTombstones,
            );
          }
          final CatalogSyncDocument mergedDoc;
          if (merge) {
            final base = await _baseStore.load();
            mergedDoc = CatalogMerge.merge(
              local: effectiveLocal,
              remote: remoteDoc,
              base: base,
            );
          } else if (localMutatedDuringPull) {
            // Preserve concurrent local additions/deletions made while pull was downloading.
            mergedDoc = CatalogMerge.merge(
              local: effectiveLocal,
              remote: remoteDoc,
              base: local,
            );
          } else {
            mergedDoc = remoteDoc;
          }
          await _applyDocument(mergedDoc);
          return (
            next: mergedDoc,
            effectiveLocal: effectiveLocal,
            usedTombstones: effectiveUsedTombstones,
          );
        });

        progress = SyncProgress(
          label: tr('正在写入本地', 'Writing locally'),
          current: 2,
          total: 3,
          cancellationToken: token,
        );
        _notify();

        var next = applied.next;
        final effectiveLocal = applied.effectiveLocal;
        final effectiveUsedTombstones = applied.usedTombstones;

        var uploadedBack = merge && !_sameDoc(next, remoteDoc);
        RemoteFileStat? finalStat;
        if (uploadedBack) {
          token.throwIfCancelled();
          final writeResult = await warnings.run(() => _writeCatalogWithConflictRetry(
            client: client,
            config: config,
            initialDoc: next,
            initialRemoteStat: remoteStat,
            allowSkipIfMatchesRemote: true,
            cancellationToken: token,
          ));
          next = writeResult.doc;
          finalStat = writeResult.stat;
          uploadedBack = writeResult.uploaded;
        } else {
          finalStat = remoteStat ?? await _safeReadRemoteStat(client, zipRemote);
        }

        await _baseStore.save(next);
        final remainingBeforeSave = <String, int>{};
        for (final entry in _tombstones.entries) {
          final usedTs = effectiveUsedTombstones[entry.key];
          final nextTs = next.tombstones[entry.key];
          if ((usedTs == null || entry.value > usedTs) &&
              (nextTs == null || entry.value > nextTs)) {
            remainingBeforeSave[entry.key] = entry.value;
          }
        }
        await _baseStore.savePendingTombstones(remainingBeforeSave);
        final mergedTombstones = Map<String, int>.from(next.tombstones);
        var hasNewerPending = remainingBeforeSave.isNotEmpty;
        for (final entry in _tombstones.entries) {
          final usedTs = effectiveUsedTombstones[entry.key];
          final nextTs = next.tombstones[entry.key];
          if ((usedTs == null || entry.value > usedTs) &&
              (nextTs == null || entry.value > nextTs)) {
            hasNewerPending = true;
          }
          final prev = mergedTombstones[entry.key] ?? 0;
          if (entry.value > prev) {
            mergedTombstones[entry.key] = entry.value;
          }
        }
        _tombstones = mergedTombstones;
        if (merge && hasNewerPending && config.autoSync) {
          _pendingAutoSync = true;
        }
        final nextHash = _catalogContentHash(next);
        await _syncStateStore.save(
          PackageVersionStore.catalogKey,
          PackageSyncState(
            configScope: scope,
            lastUploadedHash: nextHash,
            remoteFingerprint: finalStat?.fingerprint,
            localCacheHash: nextHash,
          ),
        );
        await _rememberCatalogUploadedAt(
          uploadedBack
              ? (dateTimeFromEpochMs(next.updatedAt) ?? finalStat?.modifiedAt)
              : (dateTimeFromEpochMs(remoteDoc.updatedAt) ??
                    finalStat?.modifiedAt),
        );
        lastError = null;
        progress = SyncProgress(
          label: merge
              ? tr('合并完成', 'Merge complete')
              : tr('下载完成', 'Download complete'),
          current: 3,
          total: 3,
          cancellationToken: token,
        );
        final dataChanged = !_sameDoc(next, effectiveLocal) || uploadedBack;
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
            message: warnings.prependTo(tr(
              '后台轮询合并完成并检测到变更（当前共 ${next.servers.length} 个 MCP）',
              'Background polling merge detected changes (${next.servers.length} MCPs)',
            )),
            dataChanged: true,
            duration: sw.elapsed,
          );
        }
      } on SyncCancelledException catch (error) {
        lastError = null;
        lastAction = error.message;
        _setStatus(CatalogSyncStatus.idle);
      } catch (error) {
        lastError = '$error';
        await _rememberAttempt(ok: false, shouldRecord: true);
        _setStatus(CatalogSyncStatus.error);
        debugPrint('WebDAV pull failed: $error');
        if (automatic) {
          onAutoSyncLogged?.call(
            action: tr('自动合并 MCP 清单', 'Auto merge MCP catalog'),
            ok: false,
            message: warnings.prependTo(tr(
              '后台自动合并失败：$error',
              'Background auto merge failed: $error',
            )),
            dataChanged: false,
            duration: sw.elapsed,
            error: '$error',
          );
        }
      }
    } on SyncCancelledException {
      lastError = null;
      _setStatus(CatalogSyncStatus.idle);
    } finally {
      shouldRerunAuto =
          _pendingAutoSync &&
          !_disposed &&
          status == CatalogSyncStatus.success &&
          !(isExternalSyncBusy?.call() ?? false);
      if (shouldRerunAuto) {
        _pendingAutoSync = false;
      }
      _activeCancellationToken = null;
      progress = null;
      _currentPullAutomatic = false;
      _inFlight = false;
      _activeOp = null;
      if (!op.isCompleted) op.complete();
      _notify();
    }
    if (shouldRerunAuto) {
      unawaited(mergeNow(automatic: true));
    }
  }

  Future<({CatalogSyncDocument doc, RemoteFileStat? stat, bool uploaded})>
  _writeCatalogWithConflictRetry({
    required Client client,
    required WebDavConfig config,
    required CatalogSyncDocument initialDoc,
    required RemoteFileStat? initialRemoteStat,
    required bool allowSkipIfMatchesRemote,
    SyncCancellationToken? cancellationToken,
  }) async {
    final zipRemote = WebDavZipPaths.catalogZip(config);
    var docToUpload = initialDoc;
    var expectedStat = initialRemoteStat;

    for (var attempt = 0; attempt <= maxConflictRetries; attempt++) {
      cancellationToken?.throwIfCancelled();
      final bytes = await _catalogZip.encodeDocumentBytes(docToUpload);
      final expectedSha = sha256.convert(bytes).toString();
      final ifNoneMatch = expectedStat == null;
      final rawETag = expectedStat?.eTag?.trim();
      final hasStrongETag =
          !ifNoneMatch &&
          rawETag != null &&
          rawETag.isNotEmpty &&
          !WebDavZipTransfer.isWeakETag(rawETag);
      final expectedETag = hasStrongETag ? rawETag : null;

      try {
        final saveSize = await UploadSizeWarnings.prepare(config, zipRemote, bytes);
        cancellationToken?.throwIfCancelled();
        await _zipTransfer.uploadBytesConditional(
          client: client,
          bytes: bytes,
          remotePath: zipRemote,
          expectedETag: expectedETag,
          ifNoneMatch: ifNoneMatch,
        );
        final afterStat = await _safeReadRemoteStat(
          client,
          zipRemote,
          forceRefresh: true,
        );
        if (afterStat?.size != null && afterStat!.size != bytes.length) {
          throw WebDavPreconditionFailedException(zipRemote);
        }
        // When ETag was missing or weak, verify by downloading and comparing SHA-256
        // before binding remoteFingerprint to localHash.
        if (!ifNoneMatch && !hasStrongETag && afterStat != null) {
          final readback = await _zipTransfer.downloadBytes(
            client: client,
            remotePath: zipRemote,
          );
          if (readback == null ||
              sha256.convert(readback).toString() != expectedSha) {
            throw WebDavPreconditionFailedException(zipRemote);
          }
        }
        await saveSize();
        return (doc: docToUpload, stat: afterStat, uploaded: true);
      } on WebDavPreconditionFailedException {
        if (attempt >= maxConflictRetries) rethrow;
        _zipTransfer.invalidateDirCacheForPath(client, zipRemote);
        expectedStat = await _safeReadRemoteStat(
          client,
          zipRemote,
          forceRefresh: true,
        );
        final remoteDoc =
            await _readRemoteCatalog(client, config) ?? CatalogSyncDocument.empty;
        final resolved = await _withCatalogLock(() async {
          final freshRaw = await _loadLocalDocument();
          final freshTombstones = _mergeTombstonesMax(
            freshRaw.tombstones,
            _tombstones,
          );
          final freshLocal = freshRaw.copyWith(tombstones: freshTombstones);
          final base = await _baseStore.load();
          final merged = CatalogMerge.merge(
            local: freshLocal,
            remote: remoteDoc,
            base: base,
          );
          await _applyDocument(merged);
          return merged;
        });
        if (allowSkipIfMatchesRemote && _sameDoc(resolved, remoteDoc)) {
          return (doc: resolved, stat: expectedStat, uploaded: false);
        }
        docToUpload = resolved;
      }
    }
    throw WebDavPreconditionFailedException(zipRemote);
  }

  static Map<String, int> _mergeTombstonesMax(
    Map<String, int> a,
    Map<String, int> b,
  ) {
    final merged = Map<String, int>.from(a);
    for (final entry in b.entries) {
      final prev = merged[entry.key];
      if (prev == null || entry.value > prev) {
        merged[entry.key] = entry.value;
      }
    }
    return merged;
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

  String _catalogContentHash(CatalogSyncDocument doc) {
    final sortedServers = List<SyncableServer>.from(doc.servers)
      ..sort((a, b) => a.id.compareTo(b.id));
    final sortedTombKeys = doc.tombstones.keys.toList()..sort();
    final canonical = {
      'version': doc.version,
      'servers': [for (final s in sortedServers) s.toJson()],
      'tombstones': {for (final k in sortedTombKeys) k: doc.tombstones[k]},
    };
    return sha256.convert(utf8.encode(jsonEncode(canonical))).toString();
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
      return _catalogZip.decodeBytesAsync(bytes);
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
    _notify();
  }

  @override
  void dispose() {
    _disposed = true;
    _debounceTimer?.cancel();
    _debounceTimer = null;
    stopPolling();
    super.dispose();
  }
}

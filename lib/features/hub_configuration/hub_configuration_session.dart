import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../common/app_locale.dart';
import '../../common/sync_progress.dart';
import '../../webdav/upload_size_warnings.dart';
import '../../webdav/webdav_sync_service.dart';
import '../antigravity_plugins/antigravity_plugins.dart';
import '../operation_logs/operation_log_entry.dart';
import '../operation_logs/operation_log_recorder.dart';
import '../skill_sync/skill_sync_service.dart';
import 'hub_configuration_ops.dart';
import 'hub_configuration_result.dart';

/// Manual Hub configuration Download / Merge / Upload. Owns the combined busy flag.
class HubConfigurationSession extends ChangeNotifier {
  HubConfigurationSession({
    required this._webDav,
    required this._skillSync,
    this._antigravityPlugins,
    required this._ensureReady,
    required this._currentMessage,
    required this._setMessage,
    this._logRecorder,
    this._prefetchRemoteIndex,
    this._onUploadSucceeded,
    this.portable,
    this._onDownloadOrMergeCompleted,
  });

  final WebDavSyncService _webDav;
  final SkillSyncService _skillSync;
  final AntigravityPluginSyncService? _antigravityPlugins;
  final bool Function() _ensureReady;
  final String? Function() _currentMessage;
  final void Function(String message) _setMessage;
  final OperationLogRecorder? _logRecorder;
  final Future<void> Function()? _prefetchRemoteIndex;
  final Future<void> Function()? _onUploadSucceeded;
  final Future<void> Function()? _onDownloadOrMergeCompleted;

  final Future<HubConfigurationResult> Function(bool, HubConfigurationResult)?
  portable;
  bool busy = false;
  bool downloading = false;
  SyncCancellationToken? _activeCancellationToken;
  SyncCancellationToken? get activeCancellationToken =>
      _activeCancellationToken;

  Future<HubConfigurationResult> download() async {
    final result = await _run(
      actionName: tr('下载 Hub 配置', 'Download Hub configuration'),
      action: () async {
        downloading = true;
        try {
          final base = await downloadHubConfigurationPacks(
            webDav: _webDav,
            skillSync: _skillSync,
            antigravityPlugins: _antigravityPlugins,
            beforeSync: _prefetchRemoteIndex,
          );
          activeCancellationToken?.throwIfCancelled();
          return portable == null ? base : await portable!(false, base);
        } finally {
          downloading = false;
        }
      },
    );
    if (result.ok) {
      unawaited(_onDownloadOrMergeCompleted?.call() ?? Future<void>.value());
    }
    return result;
  }

  Future<HubConfigurationResult> merge() async {
    final result = await _run(
      actionName: tr('合并 Hub 配置', 'Merge Hub configuration'),
      action: () => mergeHubConfigurationPacks(
        webDav: _webDav,
        skillSync: _skillSync,
        antigravityPlugins: _antigravityPlugins,
        beforeSync: _prefetchRemoteIndex,
      ),
    );
    if (result.ok) {
      unawaited(_onDownloadOrMergeCompleted?.call() ?? Future<void>.value());
    }
    return result;
  }

  Future<HubConfigurationResult> upload() async {
    final result = await _run(
      actionName: tr('上传 Hub 配置', 'Upload Hub configuration'),
      action: () async {
        final base = await uploadHubConfigurationPacks(
          webDav: _webDav,
          skillSync: _skillSync,
          antigravityPlugins: _antigravityPlugins,
          beforeSync: _prefetchRemoteIndex,
        );
        activeCancellationToken?.throwIfCancelled();
        return portable == null ? base : await portable!(true, base);
      },
    );
    if (result.ok) {
      unawaited(_onUploadSucceeded?.call() ?? Future<void>.value());
    }
    return result;
  }

  Future<HubConfigurationResult> _run({
    required String actionName,
    required Future<HubConfigurationResult> Function() action,
  }) async {
    final targetLabel = _antigravityPlugins != null
        ? tr(
            'Hub 配置（MCP 清单 + 文件夹资源 + Antigravity）',
            'Hub configuration (Catalog + Folders + Antigravity)',
          )
        : tr('Hub 配置（MCP 清单 + 文件夹资源）', 'Hub configuration (Catalog + Folders)');
    if (busy) {
      return HubConfigurationResult(
        ok: false,
        message: tr('同步进行中', 'Sync in progress'),
      );
    }
    if (!_ensureReady()) {
      final msg =
          _currentMessage() ??
          tr('请先配置并启用 WebDAV', 'Enable and configure WebDAV first');
      final result = HubConfigurationResult(ok: false, message: msg);
      unawaited(
        _logRecorder?.record(
              category: OperationLogCategory.sync,
              action: actionName,
              target: targetLabel,
              ok: false,
              message: msg,
            ) ??
            Future<void>.value(),
      );
      return result;
    }
    final token = SyncCancellationToken();
    _activeCancellationToken = token;
    busy = true;
    notifyListeners();
    final sw = Stopwatch()..start();
    final warnings = UploadSizeWarnings();
    try {
      final raw = await warnings.run(
        () => SyncCancellationToken.runWith(token, action),
      );
      final result = warnings.isEmpty
          ? raw
          : HubConfigurationResult(
              ok: raw.ok,
              partial: raw.partial,
              catalogOk: raw.catalogOk,
              message: warnings.prependTo(raw.message),
              pulledFiles: raw.pulledFiles,
              pushedFiles: raw.pushedFiles,
              packageCount: raw.packageCount,
            );
      sw.stop();
      if (token.isCancelled) {
        final msg = SyncCancelledException().message;
        _setMessage(msg);
        await _logRecorder?.record(
          category: OperationLogCategory.sync,
          action: actionName,
          target: targetLabel,
          ok: false,
          message: msg,
          durationMs: sw.elapsedMilliseconds,
        );
        return HubConfigurationResult(ok: false, message: msg);
      }
      _setMessage(result.message);
      await _logRecorder?.record(
        category: OperationLogCategory.sync,
        action: actionName,
        target: targetLabel,
        ok: result.ok,
        partial: result.partial,
        message: result.message,
        durationMs: sw.elapsedMilliseconds,
        pulledFiles: result.pulledFiles,
        pushedFiles: result.pushedFiles,
        packageCount: result.packageCount,
      );
      return result;
    } on SyncCancelledException catch (error) {
      sw.stop();
      _setMessage(error.message);
      await _logRecorder?.record(
        category: OperationLogCategory.sync,
        action: actionName,
        target: targetLabel,
        ok: false,
        message: error.message,
        durationMs: sw.elapsedMilliseconds,
      );
      return HubConfigurationResult(ok: false, message: error.message);
    } catch (error) {
      sw.stop();
      final msg = warnings.prependTo('$error');
      _setMessage(msg);
      await _logRecorder?.record(
        category: OperationLogCategory.sync,
        action: actionName,
        target: targetLabel,
        ok: false,
        message: msg,
        durationMs: sw.elapsedMilliseconds,
      );
      rethrow;
    } finally {
      _activeCancellationToken = null;
      busy = false;
      notifyListeners();
    }
  }
}

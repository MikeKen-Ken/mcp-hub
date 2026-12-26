import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../../common/app_locale.dart';
import '../../models/mcp_server_entry.dart';
import '../../services/mcp_paths.dart';
import '../../webdav/zip_directory_codec.dart';
import 'auto_backup_settings.dart';
import 'config_backup_service.dart';

enum AutoBackupStatus { idle, backingUp, success, skipped, error }

/// 自动备份调度、设置持久化与过期文件清理。
class AutoConfigBackupService extends ChangeNotifier {
  AutoConfigBackupService({
    required this._loadServers,
    ConfigBackupService? backupService,
    AutoBackupSettingsStore? settingsStore,
    DateTime Function()? now,
    this._defaultDirectory,
    this.isWriteBusy,
    this.onAutoBackupLogged,
  }) : _backupService = backupService ?? ConfigBackupService(),
       _settingsStore = settingsStore ?? AutoBackupSettingsStore(),
       _now = now ?? DateTime.now;

  static const autoFilePrefix = 'AgentHub-auto-backup-';

  final Future<List<McpServerEntry>> Function() _loadServers;
  final ConfigBackupService _backupService;
  final AutoBackupSettingsStore _settingsStore;
  final DateTime Function() _now;
  final String? _defaultDirectory;
  final bool Function()? isWriteBusy;
  final void Function(ConfigBackupResult result, Duration duration)?
  onAutoBackupLogged;

  AutoBackupSettings settings = const AutoBackupSettings();
  AutoBackupStatus status = AutoBackupStatus.idle;
  DateTime? lastBackupAt;
  String? lastBackupPath;
  DateTime? lastCheckAt;
  bool lastCheckSkipped = false;
  String? lastError;
  bool initialized = false;

  Timer? _timer;
  bool _inFlight = false;
  String? _lastContentFingerprint;
  String? _latestSeenZipPath;

  String? get defaultDirectory =>
      _defaultDirectory ??
      (McpPaths.hubDataRoot == null
          ? null
          : p.join(McpPaths.hubDataRoot!, 'backups'));

  String? get effectiveDirectory => settings.directory ?? defaultDirectory;

  bool get isScheduled => _timer?.isActive == true;

  Future<void> initialize() async {
    settings = await _settingsStore.load();
    final persistedState = await _settingsStore.loadState();
    final dir = effectiveDirectory;
    if (dir != null && persistedState.lastBackupDirectory == dir) {
      lastBackupAt = persistedState.lastBackupAt;
      lastBackupPath = persistedState.lastBackupPath;
      lastCheckAt = persistedState.lastCheckAt;
      lastCheckSkipped = persistedState.lastCheckSkipped;
    }
    await _syncBaselineFromDirectory(persistedState: persistedState);
    initialized = true;
    _reschedule();
    notifyListeners();
  }

  Future<void> updateSettings(AutoBackupSettings value) async {
    final previousDir = effectiveDirectory;
    settings = value.copyWith(intervalMinutes: value.intervalMinutes);
    await _settingsStore.save(settings);
    if (effectiveDirectory != previousDir) {
      _lastContentFingerprint = null;
      _latestSeenZipPath = null;
      lastCheckSkipped = false;
      await _syncBaselineFromDirectory();
    }
    _reschedule();
    notifyListeners();
  }

  /// 立即生成备份，不受内容是否变化限制。
  Future<ConfigBackupResult> backupNow({
    String? precomputedFingerprint,
    List<ZipSourceEntry>? precollectedEntries,
    List<McpServerEntry>? precollectedServers,
  }) async {
    if (_inFlight) {
      return ConfigBackupResult(
        ok: false,
        message: tr(
          '自动备份正在运行中，请稍候',
          'Automatic backup is already running; please wait',
        ),
      );
    }
    final directoryPath = effectiveDirectory;
    if (directoryPath == null || directoryPath.trim().isEmpty) {
      return ConfigBackupResult(
        ok: false,
        message: tr(
          '当前平台无可用自动备份目录',
          'No automatic backup directory is available on this platform',
        ),
      );
    }

    _inFlight = true;
    status = AutoBackupStatus.backingUp;
    lastError = null;
    notifyListeners();
    try {
      final directory = Directory(directoryPath);
      await directory.create(recursive: true);
      await cleanupExpiredBackups(directoryPath);
      final at = _now();
      final zipPath = p.join(directoryPath, _autoFileName(at));
      final servers = precollectedServers ?? await _loadServers();
      final fingerprint =
          precomputedFingerprint ?? await _safeComputeFingerprint(servers);
      final result = await _backupService.exportToZip(
        zipPath: zipPath,
        servers: servers,
        contentFingerprint: fingerprint,
        precollectedEntries: precollectedEntries,
      );
      if (result.ok) {
        _lastContentFingerprint = fingerprint;
        _latestSeenZipPath = result.path;
        lastBackupAt = at;
        lastBackupPath = result.path;
        lastCheckAt = at;
        lastCheckSkipped = false;
        status = AutoBackupStatus.success;
        await _persistState();
      } else {
        lastError = result.message;
        status = AutoBackupStatus.error;
      }
      notifyListeners();
      return result;
    } catch (error) {
      lastError = '$error';
      status = AutoBackupStatus.error;
      notifyListeners();
      return ConfigBackupResult(
        ok: false,
        message: tr('自动备份失败：$error', 'Automatic backup failed: $error'),
      );
    } finally {
      _inFlight = false;
    }
  }

  /// 定时备份入口：仅在 MCP 清单或实际导出的 Agent 配置发生变化时导出。
  Future<ConfigBackupResult> backupIfChanged() async {
    if (_inFlight) {
      return ConfigBackupResult(
        ok: false,
        message: tr(
          '自动备份正在运行中，请稍候',
          'Automatic backup is already running; please wait',
        ),
      );
    }
    if (isWriteBusy?.call() ?? false) {
      return ConfigBackupResult(
        ok: true,
        message: tr(
          '同步写入进行中，已延后本次自动备份',
          'Sync write in progress; automatic backup deferred',
        ),
      );
    }
    final directoryPath = effectiveDirectory;
    if (directoryPath == null || directoryPath.trim().isEmpty) {
      return ConfigBackupResult(
        ok: false,
        message: tr(
          '当前平台无可用自动备份目录',
          'No automatic backup directory is available on this platform',
        ),
      );
    }

    final latestZip = await _findLatestAutoBackupZip(directoryPath);
    if (latestZip?.path != _latestSeenZipPath) {
      await _syncBaselineFromDirectory();
    }

    List<McpServerEntry> servers;
    String fingerprint;
    List<ZipSourceEntry> entries;
    try {
      servers = await _loadServers();
      final collected = await _backupService.collectEntriesAndFingerprint(
        servers: servers,
      );
      entries = collected.entries;
      fingerprint = collected.fingerprint;
    } catch (error) {
      lastError = tr(
        '读取自动备份内容失败：$error',
        'Failed to read auto backup content: $error',
      );
      status = AutoBackupStatus.error;
      notifyListeners();
      return ConfigBackupResult(ok: false, message: lastError!);
    }
    if (_lastContentFingerprint != null &&
        _lastContentFingerprint == fingerprint) {
      lastCheckAt = _now();
      lastCheckSkipped = true;
      lastError = null;
      status = AutoBackupStatus.skipped;
      await _persistState();
      notifyListeners();
      return ConfigBackupResult(
        ok: true,
        message: tr(
          '配置未变化，已跳过自动备份',
          'Configuration unchanged; automatic backup skipped',
        ),
      );
    }
    return backupNow(
      precomputedFingerprint: fingerprint,
      precollectedEntries: entries,
      precollectedServers: servers,
    );
  }

  Future<void> _runScheduledBackup() async {
    final sw = Stopwatch()..start();
    final result = await backupIfChanged();
    final skippedMessage = tr(
      '配置未变化，已跳过自动备份',
      'Configuration unchanged; automatic backup skipped',
    );
    if (result.message != skippedMessage && result.path != null || !result.ok) {
      onAutoBackupLogged?.call(result, sw.elapsed);
    }
  }

  Future<String?> _safeComputeFingerprint(List<McpServerEntry> servers) async {
    try {
      return await _backupService.contentFingerprint(servers: servers);
    } catch (error) {
      debugPrint('计算自动备份内容指纹失败: $error');
      return null;
    }
  }

  Future<void> _syncBaselineFromDirectory({
    AutoBackupState? persistedState,
  }) async {
    final directoryPath = effectiveDirectory;
    if (directoryPath == null || directoryPath.trim().isEmpty) {
      _latestSeenZipPath = null;
      _lastContentFingerprint = null;
      return;
    }
    final latestZip = await _findLatestAutoBackupZip(directoryPath);
    if (latestZip == null) {
      _latestSeenZipPath = null;
      _lastContentFingerprint = null;
      return;
    }

    _latestSeenZipPath = latestZip.path;
    final manifestFp = await _backupService.readManifestFingerprint(
      latestZip.path,
    );
    if (manifestFp != null) {
      _lastContentFingerprint = manifestFp;
      if (lastBackupPath != latestZip.path) {
        lastBackupPath = latestZip.path;
        try {
          lastBackupAt = await latestZip.lastModified();
        } catch (_) {}
      }
      return;
    }

    if (persistedState != null &&
        persistedState.lastBackupDirectory == directoryPath &&
        persistedState.lastFingerprint != null) {
      _lastContentFingerprint = persistedState.lastFingerprint;
      return;
    }

    // 兼容未写入指纹的历史备份包：下次定时检查将生成一份带指纹的新基线包。
    _lastContentFingerprint = null;
  }

  Future<File?> _findLatestAutoBackupZip(String directoryPath) async {
    final directory = Directory(directoryPath);
    if (!await directory.exists()) return null;
    File? latest;
    String? latestName;
    DateTime? latestMtime;
    await for (final entity in directory.list(followLinks: false)) {
      if (entity is! File) continue;
      final name = p.basename(entity.path);
      if (!name.startsWith(autoFilePrefix) ||
          p.extension(name).toLowerCase() != '.zip') {
        continue;
      }
      if (latest == null) {
        latest = entity;
        latestName = name;
        continue;
      }
      final cmp = name.compareTo(latestName!);
      if (cmp > 0) {
        latest = entity;
        latestName = name;
        latestMtime = null;
      } else if (cmp == 0) {
        latestMtime ??= await latest.lastModified();
        final mtime = await entity.lastModified();
        if (mtime.isAfter(latestMtime)) {
          latest = entity;
          latestMtime = mtime;
        }
      }
    }
    return latest;
  }

  Future<void> _persistState() async {
    try {
      await _settingsStore.saveState(
        AutoBackupState(
          lastFingerprint: _lastContentFingerprint,
          lastBackupDirectory: effectiveDirectory,
          lastBackupAt: lastBackupAt,
          lastBackupPath: lastBackupPath,
          lastCheckAt: lastCheckAt,
          lastCheckSkipped: lastCheckSkipped,
        ),
      );
    } catch (error) {
      debugPrint('保存自动备份状态失败: $error');
    }
  }

  /// 在当前选中的自动备份目录清理过期文件。
  Future<ConfigBackupResult> cleanupNow() async {
    final directoryPath = effectiveDirectory;
    if (directoryPath == null || directoryPath.trim().isEmpty) {
      return ConfigBackupResult(
        ok: false,
        message: tr(
          '当前平台无可用自动备份目录',
          'No automatic backup directory is available on this platform',
        ),
      );
    }
    try {
      final deleted = await cleanupExpiredBackups(directoryPath);
      if (deleted == 0) {
        return ConfigBackupResult(
          ok: true,
          message: tr(
            '当前目录没有超过 ${settings.retentionDays} 天的自动备份',
            'No automatic backups older than ${settings.retentionDays} days were found in the current directory',
          ),
          path: directoryPath,
        );
      }
      return ConfigBackupResult(
        ok: true,
        message: tr(
          '已从当前目录清理 $deleted 个超过 ${settings.retentionDays} 天的自动备份',
          'Removed $deleted automatic backups older than ${settings.retentionDays} days from the current directory',
        ),
        path: directoryPath,
        fileCount: deleted,
      );
    } catch (error) {
      return ConfigBackupResult(
        ok: false,
        message: tr(
          '清理自动备份失败：$error',
          'Failed to clean up automatic backups: $error',
        ),
      );
    }
  }

  /// 只清理本功能生成且超过保留期的 zip，不影响用户手动导出的文件。
  Future<int> cleanupExpiredBackups(String directoryPath) async {
    final directory = Directory(directoryPath);
    if (!await directory.exists()) return 0;
    final cutoff = _now().subtract(Duration(days: settings.retentionDays));
    var deleted = 0;
    await for (final entity in directory.list(followLinks: false)) {
      if (entity is! File) continue;
      final name = p.basename(entity.path);
      if (!name.startsWith(autoFilePrefix) ||
          p.extension(name).toLowerCase() != '.zip') {
        continue;
      }
      if ((await entity.lastModified()).isBefore(cutoff)) {
        await entity.delete();
        deleted += 1;
      }
    }
    return deleted;
  }

  String _autoFileName(DateTime at) {
    final local = at.toLocal();
    String two(int value) => value.toString().padLeft(2, '0');
    return '$autoFilePrefix'
        '${local.year}${two(local.month)}${two(local.day)}-'
        '${two(local.hour)}${two(local.minute)}${two(local.second)}.zip';
  }

  void _reschedule() {
    _timer?.cancel();
    _timer = null;
    if (!settings.enabled || !McpPaths.isDesktopSupported) return;
    _timer = Timer.periodic(
      Duration(minutes: settings.intervalMinutes),
      (_) => unawaited(_runScheduledBackup()),
    );
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }
}

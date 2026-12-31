import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../common/app_locale.dart';
import 'app_update_constants.dart';
import 'app_update_installer.dart';
import 'github_release_client.dart';
import 'github_release_models.dart';
import 'version_compare.dart';

/// 检查、下载并安装来自 GitHub Release 的更新。
class AppUpdateService {
  AppUpdateService({
    GithubReleaseClient? client,
    AppUpdateInstaller? installer,
    Future<PackageInfo> Function()? packageInfoLoader,
    Future<SharedPreferences> Function()? prefsLoader,
    String Function()? executablePathProvider,
    this.isWindowsOverride,
    this.isAndroidOverride,
  }) : _client = client ?? GithubReleaseClient(),
       _installer = installer ?? AppUpdateInstaller(),
       _packageInfoLoader = packageInfoLoader ?? PackageInfo.fromPlatform,
       _prefsLoader = prefsLoader ?? SharedPreferences.getInstance,
       _executablePathProvider =
           executablePathProvider ?? (() => Platform.resolvedExecutable);

  final GithubReleaseClient _client;
  final AppUpdateInstaller _installer;
  final Future<PackageInfo> Function() _packageInfoLoader;
  final Future<SharedPreferences> Function() _prefsLoader;
  final String Function() _executablePathProvider;
  @visibleForTesting
  final bool? isWindowsOverride;
  @visibleForTesting
  final bool? isAndroidOverride;

  bool get _isWindows => isWindowsOverride ?? (!kIsWeb && Platform.isWindows);
  bool get _isAndroid => isAndroidOverride ?? (!kIsWeb && Platform.isAndroid);

  bool get isSupported =>
      isWindowsOverride != null || isAndroidOverride != null
          ? (_isWindows || _isAndroid)
          : _installer.isSupported;

  Future<AppUpdateCheckResult> checkForUpdate() async {
    final info = await _packageInfoLoader();
    final currentVersion = info.version;
    final currentBuild = info.buildNumber;

    if (!isSupported) {
      return AppUpdateCheckResult(
        currentVersion: currentVersion,
        currentBuild: currentBuild,
        message: tr(
          '当前平台不支持应用内更新',
          'In-app updates are not supported on this platform',
        ),
      );
    }

    final releases = await _client.fetchReleases();
    final published = releases.where((r) => !r.prerelease).toList();
    final pool = published.isNotEmpty ? published : releases;
    if (pool.isEmpty) {
      return AppUpdateCheckResult(
        currentVersion: currentVersion,
        currentBuild: currentBuild,
        message: tr(
          '暂无已发布的 Release（草稿版本对客户端不可见）',
          'No published release is available (drafts are not visible to clients)',
        ),
      );
    }

    final release = pool.first;
    final asset = await _client.resolvePlatformAsset(
      release,
      android: _isAndroid,
      windows: _isWindows,
    );
    if (asset == null) {
      return AppUpdateCheckResult(
        currentVersion: currentVersion,
        currentBuild: currentBuild,
        release: release,
        message: tr(
          '该版本暂无适用于当前平台的安装包',
          'This release has no installer for the current platform',
        ),
      );
    }

    final newer = VersionCompare.isNewer(release.versionLabel, currentVersion);
    final rebuilt = await _isSameVersionNewerAsset(
      release.versionLabel,
      asset,
      currentVersion: currentVersion,
    );
    final updateAvailable = newer || rebuilt;

    return AppUpdateCheckResult(
      currentVersion: currentVersion,
      currentBuild: currentBuild,
      release: release,
      asset: asset,
      updateAvailable: updateAvailable,
      isSameVersionRefresh: !newer && rebuilt,
      message: updateAvailable
          ? (newer
                ? tr(
                    '发现新版本 ${release.versionLabel}',
                    'New version ${release.versionLabel} found',
                  )
                : tr(
                    '当前版本有更新构建可用',
                    'A refreshed build of the same version is available',
                  ))
          : tr('当前已是最新版本', 'You are up to date'),
    );
  }

  Future<bool> _isSameVersionNewerAsset(
    String remoteVersion,
    GithubReleaseAsset asset, {
    required String currentVersion,
  }) async {
    if (VersionCompare.compare(remoteVersion, currentVersion) != 0) {
      return false;
    }
    final updatedAt = asset.updatedAt;
    if (updatedAt == null) return false;
    final receipt = File(
      p.join(p.dirname(_executablePathProvider()), '.hub-installed-at'),
    );
    final raw = _isWindows
        ? (await receipt.exists() ? await receipt.readAsString() : null)
        : (await _prefsLoader()).getString(
            AppUpdateConstants.prefsLastAssetUpdatedAt,
          );
    if (raw == null || raw.isEmpty) {
      // 首次：同版本不提示，避免刚装完就再下一次
      return false;
    }
    final last = DateTime.tryParse(raw);
    if (last == null) return false;
    return updatedAt.isAfter(last);
  }

  Future<void> markAssetInstalled(GithubReleaseAsset asset) async {
    final prefs = await _prefsLoader();
    final stamp = (asset.updatedAt ?? DateTime.now().toUtc()).toIso8601String();
    await prefs.setString(AppUpdateConstants.prefsLastAssetUpdatedAt, stamp);
  }

  Future<void> skipVersion(String version) async {
    final prefs = await _prefsLoader();
    await prefs.setString(AppUpdateConstants.prefsSkippedVersion, version);
  }

  Future<String?> skippedVersion() async {
    final prefs = await _prefsLoader();
    return prefs.getString(AppUpdateConstants.prefsSkippedVersion);
  }

  /// Compare against a checksum-verified official ZIP, not the local version label.
  Future<bool> repairWindows(
    AppUpdateCheckResult check, {
    void Function(double?)? onProgress,
    Future<void> Function()? onBeforeExit,
  }) async {
    final release = check.release;
    final asset = check.asset;
    final current = await _packageInfoLoader();
    if (!_isWindows ||
        release == null ||
        asset == null ||
        VersionCompare.compare(release.versionLabel, current.version) != 0) {
      throw StateError(tr('请先更新至最新版本。', 'Update to the latest version first.'));
    }
    return _windowsInstall(
      asset,
      release.versionLabel,
      true,
      onProgress,
      onBeforeExit: onBeforeExit,
    );
  }

  Future<bool> _windowsInstall(
    GithubReleaseAsset asset,
    String version,
    bool repair,
    void Function(double?)? progress, {
    Future<void> Function()? onBeforeExit,
  }) async {
    final expected = await _client.windowsChecksum(asset);
    final temp = await (await getTemporaryDirectory()).createTemp(
      'mcp_hub_zip_',
    );
    final file = File(p.join(temp.path, 'download.zip'));
    Directory? source;
    Directory? extractRoot;
    try {
      await _client.downloadAsset(asset, file, onProgress: progress);
      if (await AppUpdateInstaller.digest(file) != expected) {
        throw StateError(
          tr('安装包 SHA-256 校验失败，已停止。', 'Installer SHA-256 mismatch.'),
        );
      }
      source = await _installer.extractZip(file);
      extractRoot = p.basename(source.parent.path).startsWith('mcp_hub_update_')
          ? source.parent
          : source;
    } finally {
      if (await temp.exists()) {
        await temp.delete(recursive: true);
      }
    }
    try {
      for (final rel in [
        'mcp_hub.exe',
        'data/app.so',
        'flutter_windows.dll',
        'CodexTray-$version/CodexTweaks.Windows.exe',
        'CodexTray-$version/CodexTweaks.Windows.dll',
        'CodexTray-$version/codex-tweaks-backend.exe',
      ]) {
        final required = File(p.join(source.path, rel));
        if (!await required.exists() || await required.length() == 0) {
          throw const FormatException('Incomplete Windows payload');
        }
      }
      if (repair &&
          await AppUpdateInstaller.matchesPayload(
            source,
            File(_executablePathProvider()).parent,
          )) {
        await _safeDeleteDir(extractRoot);
        return false;
      }
      await _installer.applyWindowsZipUpdate(
        source,
        publishedAt: asset.updatedAt,
        onBeforeExit: onBeforeExit,
      );
      return true;
    } catch (_) {
      await _safeDeleteDir(extractRoot);
      rethrow;
    }
  }

  Future<void> _safeDeleteDir(Directory? dir) async {
    if (dir == null) return;
    try {
      if (await dir.exists()) {
        await dir.delete(recursive: true);
      }
    } catch (_) {}
  }

  /// 下载并安装；Windows 成功时进程会退出。
  Future<void> downloadAndInstall(
    AppUpdateCheckResult check, {
    void Function(double? progress)? onProgress,
    Future<void> Function()? onBeforeExit,
  }) async {
    final release = check.release;
    final asset = check.asset;
    if (release == null || asset == null || !check.updateAvailable) {
      throw StateError(tr('当前没有可安装的更新', 'No update is available to install'));
    }

    if (_isWindows) {
      await _windowsInstall(
        asset,
        release.versionLabel,
        false,
        onProgress,
        onBeforeExit: onBeforeExit,
      );
      return;
    }
    final tempDir = await getTemporaryDirectory();
    final downloadPath = p.join(tempDir.path, 'mcp_hub_download_${asset.name}');
    final file = File(downloadPath);
    if (await file.exists()) {
      await file.delete();
    }

    try {
      await _client.downloadAsset(asset, file, onProgress: onProgress);
      if (_isAndroid) {
        final expected = await _client.optionalChecksum(asset);
        if (expected != null &&
            await AppUpdateInstaller.digest(file) != expected) {
          throw StateError(
            tr('安装包 SHA-256 校验失败，已停止。', 'Installer SHA-256 mismatch.'),
          );
        }
        await _installer.installAndroidApk(file);
        await markAssetInstalled(asset);
        return;
      }
    } catch (_) {
      try {
        if (await file.exists()) await file.delete();
      } catch (_) {}
      rethrow;
    }

    throw UnsupportedError(
      tr(
        '当前平台不支持自动安装更新',
        'Automatic installation is not supported on this platform',
      ),
    );
  }

  void dispose() => _client.close();
}

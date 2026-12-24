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
  }) : _client = client ?? GithubReleaseClient(),
       _installer = installer ?? AppUpdateInstaller(),
       _packageInfoLoader = packageInfoLoader ?? PackageInfo.fromPlatform,
       _prefsLoader = prefsLoader ?? SharedPreferences.getInstance;

  final GithubReleaseClient _client;
  final AppUpdateInstaller _installer;
  final Future<PackageInfo> Function() _packageInfoLoader;
  final Future<SharedPreferences> Function() _prefsLoader;

  bool get isSupported => _installer.isSupported;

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
      android: !kIsWeb && Platform.isAndroid,
      windows: !kIsWeb && Platform.isWindows,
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
    final rebuilt = await _isSameVersionNewerAsset(release.versionLabel, asset);
    final updateAvailable = newer || rebuilt;

    return AppUpdateCheckResult(
      currentVersion: currentVersion,
      currentBuild: currentBuild,
      release: release,
      asset: asset,
      updateAvailable: updateAvailable,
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
    GithubReleaseAsset asset,
  ) async {
    if (VersionCompare.compare(
          remoteVersion,
          (await _packageInfoLoader()).version,
        ) !=
        0) {
      return false;
    }
    final updatedAt = asset.updatedAt;
    if (updatedAt == null) return false;
    final receipt = File(
      p.join(p.dirname(Platform.resolvedExecutable), '.hub-installed-at'),
    );
    final raw = Platform.isWindows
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
  }) async {
    final release = check.release;
    final asset = check.asset;
    final current = await _packageInfoLoader();
    if (!Platform.isWindows ||
        release == null ||
        asset == null ||
        VersionCompare.compare(release.versionLabel, current.version) != 0) {
      throw StateError(tr('请先更新至最新版本。', 'Update to the latest version first.'));
    }
    return _windowsInstall(asset, release.versionLabel, true, onProgress);
  }

  Future<bool> _windowsInstall(
    GithubReleaseAsset asset,
    String version,
    bool repair,
    void Function(double?)? progress,
  ) async {
    final expected = await _client.windowsChecksum(asset);
    final temp = await (await getTemporaryDirectory()).createTemp(
      'mcp_hub_zip_',
    );
    final file = File(p.join(temp.path, 'download.zip'));
    late Directory source;
    try {
      await _client.downloadAsset(asset, file, onProgress: progress);
      if (await AppUpdateInstaller.digest(file) != expected) {
        throw StateError(
          tr('安装包 SHA-256 校验失败，已停止。', 'Installer SHA-256 mismatch.'),
        );
      }
      source = await _installer.extractZip(file);
    } finally {
      await temp.delete(recursive: true);
    }
    for (final rel in [
      'mcp_hub.exe',
      'data/app.so',
      'flutter_windows.dll',
      'CodexTray-$version/CodexTweaks.Windows.exe',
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
          File(Platform.resolvedExecutable).parent,
        )) {
      await source.delete(recursive: true);
      return false;
    }
    await _installer.applyWindowsZipUpdate(
      source,
      publishedAt: asset.updatedAt,
    );
    return true;
  }

  /// 下载并安装；Windows 成功时进程会退出。
  Future<void> downloadAndInstall(
    AppUpdateCheckResult check, {
    void Function(double? progress)? onProgress,
  }) async {
    final release = check.release;
    final asset = check.asset;
    if (release == null || asset == null || !check.updateAvailable) {
      throw StateError(tr('当前没有可安装的更新', 'No update is available to install'));
    }

    if (!kIsWeb && Platform.isWindows) {
      await _windowsInstall(asset, release.versionLabel, false, onProgress);
      return;
    }
    final tempDir = await getTemporaryDirectory();
    final downloadPath = p.join(tempDir.path, 'mcp_hub_download_${asset.name}');
    final file = File(downloadPath);
    if (await file.exists()) {
      await file.delete();
    }

    await _client.downloadAsset(asset, file, onProgress: onProgress);

    if (!kIsWeb && Platform.isAndroid) {
      await _installer.installAndroidApk(file);
      await markAssetInstalled(asset);
      return;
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

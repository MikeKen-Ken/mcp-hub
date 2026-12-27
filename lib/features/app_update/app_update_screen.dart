import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:provider/provider.dart';

import '../../common/app_locale.dart';
import '../../common/app_motion.dart';
import '../../common/app_theme.dart';
import '../../controllers/hub_controller.dart';
import '../../widgets/hub_notice/hub_notice.dart';
import '../../widgets/settings_section.dart';
import 'app_update_service.dart';
import 'github_release_models.dart';

/// 检查并安装来自 GitHub Release 的更新。
class AppUpdateScreen extends StatefulWidget {
  const AppUpdateScreen({super.key, this.service});

  final AppUpdateService? service;

  @override
  State<AppUpdateScreen> createState() => _AppUpdateScreenState();
}

class _AppUpdateScreenState extends State<AppUpdateScreen> {
  late final AppUpdateService _service;
  late final bool _ownsService;
  PackageInfo? _info;
  AppUpdateCheckResult? _check;
  String? _error;
  bool _busy = false;
  double? _progress;

  @override
  void initState() {
    super.initState();
    _ownsService = widget.service == null;
    _service = widget.service ?? AppUpdateService();
    unawaited(_load());
  }

  @override
  void dispose() {
    if (_ownsService) _service.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final info = await PackageInfo.fromPlatform();
    if (!mounted) return;
    setState(() => _info = info);
    await _checkUpdate();
  }

  Future<void> _checkUpdate() async {
    setState(() {
      _busy = true;
      _error = null;
      _progress = null;
    });
    try {
      final result = await _service.checkForUpdate();
      if (!mounted) return;
      setState(() {
        _check = result;
        _busy = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = '$e';
        _busy = false;
      });
    }
  }

  Future<void> _confirmAndRepair() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogCtx) => AlertDialog(
        title: Text(tr('确认检测并修复？', 'Confirm Check and Repair?')),
        content: Text(
          tr(
            '将下载同版本正式安装包并核对本地安装文件。若发现缺失或损坏的文件，将自动替换并重启应用（您的本地配置与 MCP 数据会保留）。',
            'This will download the matching official release and verify installed files. If any differences are found, files will be repaired and the app will restart automatically (your local settings and MCP data are preserved).',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogCtx).pop(false),
            child: Text(tr('取消', 'Cancel')),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogCtx).pop(true),
            child: Text(tr('开始检测并修复', 'Check and Repair')),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    await _install(repair: true);
  }

  Future<void> _shutdownHubIfMounted() async {
    if (!mounted) return;
    try {
      await context.read<HubController>().shutdown();
    } catch (_) {
      // Standalone tests may mount AppUpdateScreen without a HubController provider.
    }
  }

  Future<void> _install({bool repair = false}) async {
    final check = _check;
    if (check == null || (!repair && !check.updateAvailable)) return;
    setState(() {
      _busy = true;
      _error = null;
      _progress = 0;
    });
    try {
      void progress(double? p) {
        if (mounted) setState(() => _progress = p);
      }

      if (repair) {
        final changed = await _service.repairWindows(
          check,
          onProgress: progress,
          onBeforeExit: _shutdownHubIfMounted,
        );
        if (!mounted) return;
        if (!changed) {
          setState(() {
            _busy = false;
            _progress = null;
          });
          showHubNotice(
            context,
            message: tr(
              '安装文件与正式包一致，无需修复。',
              'Files match the official release.',
            ),
            ok: true,
          );
          return;
        }
      } else {
        await _service.downloadAndInstall(
          check,
          onProgress: progress,
          onBeforeExit: _shutdownHubIfMounted,
        );
      }
      if (!mounted) return;
      setState(() => _busy = false);
      showHubNotice(
        context,
        message: tr(
          '已启动安装程序，请按提示完成更新',
          'Installer launched; follow the prompts to complete the update',
        ),
        ok: true,
      );
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = '$e';
        _busy = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final info = _info;
    final check = _check;
    final theme = Theme.of(context);
    final versionLabel = info == null
        ? tr('加载中…', 'Loading…')
        : '${info.version}（${info.buildNumber}）';

    return Scaffold(
      appBar: AppBar(title: Text(tr('检查更新', 'Check for Updates'))),
      body: Align(
        alignment: Alignment.topCenter,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 760),
          child: ListView(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
            children: [
              SettingsSection(
                icon: Icons.system_update_alt_outlined,
                title: tr('软件更新', 'Software Updates'),
                subtitle: tr(
                  '从 GitHub Releases 获取安装包',
                  'Get installers from GitHub Releases',
                ),
                children: [
                  ListTile(
                    leading: const Icon(Icons.info_outline),
                    title: Text(tr('当前版本', 'Current version')),
                    subtitle: Text(
                      versionLabel,
                      style: AppTypography.tabularFigures(
                        theme.textTheme.bodySmall!,
                      ),
                    ),
                  ),
                  if (Platform.isWindows &&
                      check?.asset != null &&
                      check!.release?.versionLabel == check.currentVersion)
                    ListTile(
                      leading: const Icon(Icons.build_outlined),
                      title: Text(tr('检测并修复', 'Check and repair')),
                      subtitle: Text(
                        tr(
                          '下载同版本正式包核对文件。发现差异时会自动修复并重启，保留用户配置。',
                          'Download the matching release. Repair differences and restart automatically, keeping your settings.',
                        ),
                      ),
                      onTap: _busy ? null : _confirmAndRepair,
                    ),
                  if (check?.release != null)
                    ListTile(
                      leading: const Icon(Icons.new_releases_outlined),
                      title: Text(
                        tr(
                          '最新版本 ${check!.release!.versionLabel}',
                          'Latest ${check.release!.versionLabel}',
                        ),
                      ),
                      subtitle: Text(
                        check.message ??
                            (check.updateAvailable
                                ? tr('发现可用更新', 'An update is available')
                                : tr('已是最新版本', 'You are up to date')),
                      ),
                    ),
                  if (_progress != null) ...[
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          LinearProgressIndicator(value: _progress),
                          const SizedBox(height: 6),
                          Text(
                            tr(
                              '已下载 ${((_progress ?? 0) * 100).toStringAsFixed(0)}%',
                              'Download ${((_progress ?? 0) * 100).toStringAsFixed(0)}%',
                            ),
                            style: AppTypography.tabularFigures(
                              theme.textTheme.bodySmall!,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                  if (_error != null)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                      child: Text(
                        _error!,
                        style: TextStyle(color: theme.colorScheme.error),
                      ),
                    ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(12, 4, 12, 12),
                    child: Row(
                      children: [
                        Expanded(
                          child: OutlinedButton(
                            onPressed: _busy ? null : _checkUpdate,
                            child: Text(tr('重新检查', 'Check again')),
                          ),
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: FilledButton(
                            onPressed:
                                _busy ||
                                    check == null ||
                                    !check.updateAvailable ||
                                    !_service.isSupported
                                ? null
                                : _install,
                            child: Text(
                              check?.updateAvailable == true
                                  ? tr('下载并安装', 'Download and install')
                                  : tr('无需更新', 'No update needed'),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              if (check?.release?.body.trim().isNotEmpty == true) ...[
                const SizedBox(height: 16),
                SettingsSection(
                  icon: Icons.notes_outlined,
                  title: tr('更新说明', 'Release Notes'),
                  children: [
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
                      child: SelectableText(check!.release!.body.trim()),
                    ),
                  ],
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// 启动时若有更新则提示（可跳过该版本）。
Future<void> maybePromptAppUpdate(BuildContext context) async {
  final service = AppUpdateService();
  try {
    if (!service.isSupported) return;
    final result = await service.checkForUpdate();
    if (!result.updateAvailable || result.release == null) return;
    final skipped = await service.skippedVersion();
    if (skipped != null &&
        skipped == result.release!.versionLabel &&
        !result.isSameVersionRefresh) {
      return;
    }
    if (!context.mounted) return;
    final action = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(
          tr(
            '发现新版本 ${result.release!.versionLabel}',
            'New version ${result.release!.versionLabel} found',
          ),
        ),
        content: Text(
          result.message ?? tr('是否打开更新页面？', 'Open the update page?'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, 'skip'),
            child: Text(tr('跳过此版本', 'Skip this version')),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, 'later'),
            child: Text(tr('稍后', 'Later')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, 'update'),
            child: Text(tr('立即更新', 'Update')),
          ),
        ],
      ),
    );
    if (!context.mounted) return;
    if (action == 'skip') {
      await service.skipVersion(result.release!.versionLabel);
    } else if (action == 'update') {
      await pushAppPage<void>(context, AppUpdateScreen(service: service));
      return;
    }
  } catch (_) {
    // 启动检查失败静默忽略
  } finally {
    service.dispose();
  }
}

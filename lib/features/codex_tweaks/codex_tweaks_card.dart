import 'dart:io';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../common/app_locale.dart';
import '../../common/app_theme.dart';
import '../../controllers/hub_controller.dart';
import '../../webdav/upload_size_warnings.dart';
import '../../webdav/webdav_sync_service.dart';
import '../../widgets/sync_resource_card_shell.dart';
import '../antigravity_plugins/antigravity_plugins.dart';
import '../hub_configuration/hub_configuration_session.dart';
import '../hub_configuration/tray_settings.dart';
import '../hub_configuration/widgets/directory_path_row.dart';
import '../skill_sync/skill_sync.dart';
import 'codex_tweaks_sync.dart';

class CodexTweaksCard extends StatefulWidget {
  const CodexTweaksCard({super.key, this.sync});
  final CodexTweaksSync? sync;

  @override
  State<CodexTweaksCard> createState() => _CodexTweaksCardState();
}

class _CodexTweaksCardState extends State<CodexTweaksCard> {
  late final CodexTweaksSync service =
      widget.sync ?? CodexTweaksSync(CodexTweaksSync.windowsRoot()!);
  List<CodexPackage> local = [];
  bool busy = false;
  bool confirming = false;
  String? status;
  bool failed = false;
  final backups = <String, String>{};

  @override
  void initState() {
    super.initState();
    _run();
  }

  String describe(CodexPackage? value) => value == null
      ? tr('暂无', 'None')
      : 'v${value.version}  ·  ${value.count} ${tr("个文件", "files")}  ·  ${value.fingerprint.substring(0, 12)}';

  Future<void> _run({bool? upload}) async {
    if (busy) return;
    final hub = context.read<HubController>();
    final config = hub.webDavConfig;
    final warnings = UploadSizeWarnings();
    setState(() {
      busy = true;
      failed = false;
      status = null;
    });
    try {
      if (upload != null &&
          widget.sync == null &&
          !await TraySettings.installed()) {
        status = tr('未检测到 Codex，已跳过同步。', 'Codex not installed. Skipped.');
        return;
      }
      final installed = <CodexPackage>[];
      final changes =
          <
            ({
              CodexTweaksSync sync,
              CodexPackage? current,
              CodexPackage? cloud,
              CodexPackage source,
            })
          >[];
      var found = false;
      for (final sync in await service.discover(
        remoteConfig: upload == false ? config : null,
      )) {
        final current = await sync.local();
        if (current != null) installed.add(current);
        if (upload == null || (upload && current == null)) continue;
        final cloud = await sync.remote(config);
        final source = upload ? current : cloud;
        if (source == null) {
          if (sync.id != 'ct-ken') throw const CodexSyncConflict();
          continue;
        }
        found = true;
        if (cloud?.fingerprint != current?.fingerprint) {
          changes.add((
            sync: sync,
            current: current,
            cloud: cloud,
            source: source,
          ));
        }
      }
      if (!mounted) return;
      if (upload != false) setState(() => local = installed);
      if (upload == null) return;
      if (!found) {
        status = tr('来源端没有可同步的 ct-ken 插件。', 'No ct-ken packages at source.');
        return;
      }
      if (changes.isEmpty) {
        status = tr('两端内容相同，无需覆盖。', 'Already identical. No changes made.');
        return;
      }
      final action = upload
          ? tr('上传到云端', 'Upload')
          : tr('下载并应用', 'Download and apply');
      setState(() => confirming = true);
      final yes = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text('ct-ken · $action'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                for (final item in changes) ...[
                  Text(item.sync.id),
                  Text('${tr("本机", "Local")}   ${describe(item.current)}'),
                  Text('${tr("云端", "Cloud")}   ${describe(item.cloud)}'),
                  SelectableText(
                    'SHA-256\n${item.source.fingerprint}',
                    style: AppTypography.monoOf(
                      ctx,
                      fontSize: 12,
                      color: Theme.of(ctx).colorScheme.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(height: 10),
                ],
                const SizedBox(height: 14),
                Text(
                  upload
                      ? tr(
                          '将上传以上插件，覆盖云端同名包。不会上传账号、授权或设备偏好。',
                          'Upload listed packages and replace matching copies. Accounts, permissions and preferences stay local.',
                        )
                      : tr(
                          '仅应用来自可信电脑的代码。请核对上方摘要。旧版会在本机备份。应用后在 Codex Tweaks 中更新功能包并核对 Node 授权。',
                          'Only install code you trust. Compare the fingerprints. Your current package will be backed up. Rebuild in Codex Tweaks and review Node permissions.',
                        ),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: Text(tr('取消', 'Cancel')),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: Text(action),
            ),
          ],
        ),
      );
      if (!mounted || yes != true) return;
      setState(() => confirming = false);
      for (final item in changes) {
        if (hub.webDavConfig != config) throw const CodexSyncConflict();
        if (upload) {
          await warnings.run(
            () => item.sync.upload(config, item.source, item.cloud?.fingerprint),
          );
        } else {
          final path = await item.sync.apply(
            item.source,
            item.current?.fingerprint,
          );
          if (path != null) backups[item.sync.id] = path;
          local = [...local.where((e) => e.id != item.sync.id), item.source];
        }
      }
      final names = changes.map((e) => e.sync.id).join(', ');
      status = upload
          ? warnings.prependTo(tr('已上传并回读校验 $names。', 'Uploaded and verified $names.'))
          : tr(
              '已写入 $names。请在 Codex Tweaks 中刷新并更新功能包，按提示核对授权。',
              'Installed $names. Refresh and rebuild in Codex Tweaks, then review permissions.',
            );
    } catch (e) {
      failed = true;
      status = switch (e) {
        CodexSyncConflict() => tr(
          '本机或云端已变化，请重新比较。',
          'Local or remote changed. Compare again.',
        ),
        FormatException() => tr(
          '包结构或内容校验失败，请检查 ct-ken 源文件。',
          'Package validation failed. Check ct-ken sources.',
        ),
        FileSystemException() => tr(
          '无法读写本机目录，请检查权限或文件占用。',
          'Check local permissions and file locks.',
        ),
        _ => tr(
          '同步未完成，请检查 WebDAV 连接和插件包。',
          'Sync incomplete. Check WebDAV and the package.',
        ),
      };
      status = warnings.prependTo(status!);
    } finally {
      if (mounted) {
        setState(() {
          busy = false;
          confirming = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final webDavReady = context.select<HubController, bool>(
      (h) => h.isWebDavReady,
    );
    final hubConfiguration =
        context.select<HubController, HubConfigurationSession>(
          (h) => h.hubConfiguration,
        );
    final webDavSync = context.select<HubController, WebDavSyncService>(
      (h) => h.webDavSync,
    );
    final skillSync = context.select<HubController, SkillSyncService>(
      (h) => h.skillSync,
    );
    final antigravityPlugins =
        context.select<HubController, AntigravityPluginSyncService>(
          (h) => h.antigravityPlugins,
        );
    final hub = context.read<HubController>();
    final theme = Theme.of(context);
    return ListenableBuilder(
      listenable: Listenable.merge([
        hubConfiguration,
        webDavSync,
        skillSync,
        antigravityPlugins,
      ]),
      builder: (context, _) {
        final ready = !busy && webDavReady && !hub.isSyncBusy;
        return SyncResourceCardShell(
          icon: Icons.auto_fix_high_outlined,
          title:
              '${local.isEmpty ? 'ct-ken' : local.first.id}  ·  ${local.isEmpty ? tr("未安装", "Not installed") : describe(local.first)}',
          padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
          badges: [
            IconButton(
              tooltip: tr('刷新本机版本', 'Refresh local version'),
              onPressed: busy ? null : () => _run(),
              icon: const Icon(Icons.refresh, size: 18),
            ),
          ],
          subtitle: Text(
            tr(
              '这里单独同步插件代码。迁移外观和托盘启动请用上方「上传 / 下载 Hub 配置」。账号与授权保留在本机。',
              'Code only. Use Hub upload or download for appearance and tray startup. Accounts and permissions stay local.',
            ),
            style: theme.textTheme.bodySmall,
          ),
          beforeActions: [
            for (final pkg in local.skip(1))
              Text(
                '${pkg.id}  ·  ${describe(pkg)}',
                style: AppTypography.tabularFigures(theme.textTheme.bodySmall!),
              ),
            DirectoryPathRow(
              label: tr('本机目录', 'Local folder'),
              displayPath: service.packages.path,
              directoryPath: service.packages.path,
              enabled: local.isNotEmpty,
            ),
            for (final backup in backups.entries)
              DirectoryPathRow(
                label: '${backup.key} · ${tr('上版备份', 'Previous version')}',
                displayPath: backup.value,
                directoryPath: backup.value,
                enabled: true,
              ),
            if (busy && !confirming) const LinearProgressIndicator(),
            if (!webDavReady)
              Text(
                tr('请先在同步中心启用 WebDAV。', 'Enable WebDAV in Sync Hub first.'),
                style: theme.textTheme.bodySmall,
              ),
            if (status != null)
              SelectableText(
                status!,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: failed
                      ? theme.colorScheme.error
                      : theme.colorScheme.primary,
                ),
              ),
          ],
          actions: Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              OutlinedButton.icon(
                onPressed: ready && local.isNotEmpty
                    ? () => _run(upload: true)
                    : null,
                icon: const Icon(Icons.cloud_upload_outlined, size: 17),
                label: Text(tr('上传到云端', 'Upload')),
              ),
              OutlinedButton.icon(
                onPressed: ready ? () => _run(upload: false) : null,
                icon: const Icon(Icons.cloud_download_outlined, size: 17),
                label: Text(tr('下载并应用', 'Download and apply')),
              ),
            ],
          ),
        );
      },
    );
  }
}

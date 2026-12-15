import 'dart:io';
import '../hub_configuration/tray_settings.dart';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../common/app_locale.dart';
import '../../controllers/hub_controller.dart';
import '../hub_configuration/widgets/directory_path_row.dart';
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
  CodexPackage? local;
  bool busy = false;
  bool confirming = false;
  String? status;
  bool failed = false;
  String? backup;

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
      final current = await service.local();
      if (!mounted) return;
      setState(() => local = current);
      if (upload == null) return;
      final cloud = await service.remote(config);
      if (!mounted) return;
      final source = upload ? current : cloud;
      if (source == null) {
        status = upload
            ? tr('未找到已安装的 ct-ken。', 'ct-ken is not installed.')
            : tr(
                '云端还没有 ct-ken，请先在源电脑上传。',
                'Upload ct-ken from the source PC first.',
              );
        return;
      }
      if (cloud?.fingerprint == current?.fingerprint) {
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
                Text('${tr("本机", "Local")}   ${describe(current)}'),
                Text('${tr("云端", "Cloud")}   ${describe(cloud)}'),
                const SizedBox(height: 14),
                Text(
                  upload
                      ? tr(
                          '将替换云端的 ct-ken 包。不会上传账号、授权或设备偏好。',
                          'Replace the cloud ct-ken package. Accounts, permissions and preferences stay local.',
                        )
                      : tr(
                          '仅应用来自可信电脑的代码。请核对上方摘要。旧版会在本机备份。应用后在 Codex Tweaks 中更新功能包并核对 Node 授权。',
                          'Only install code you trust. Compare the fingerprints. Your current package will be backed up. Rebuild in Codex Tweaks and review Node permissions.',
                        ),
                ),
                const SizedBox(height: 10),
                SelectableText(
                  'SHA-256\n${source.fingerprint}',
                  style: Theme.of(ctx).textTheme.bodySmall,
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
      if (hub.webDavConfig != config) throw const CodexSyncConflict();
      if (upload) {
        await service.upload(config, source, cloud?.fingerprint);
        status = tr(
          '已上传并回读校验 ct-ken v${source.version}。',
          'Uploaded and verified ct-ken v${source.version}.',
        );
      } else {
        backup = await service.apply(source, current?.fingerprint);
        local = await service.local();
        status = tr(
          '已写入 v${source.version}。请在 Codex Tweaks 中刷新并更新功能包，按提示核对授权。',
          'Installed v${source.version}. Refresh and rebuild in Codex Tweaks, then review permissions.',
        );
      }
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
    final hub = context.watch<HubController>();
    final ready = !busy && hub.isWebDavReady && !hub.isSyncBusy;
    final theme = Theme.of(context);
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    'ct-ken  ·  ${local == null ? tr("未安装", "Not installed") : describe(local)}',
                    style: theme.textTheme.titleMedium,
                  ),
                ),
                IconButton(
                  tooltip: tr('刷新本机版本', 'Refresh local version'),
                  onPressed: busy ? null : () => _run(),
                  icon: const Icon(Icons.refresh, size: 18),
                ),
              ],
            ),
            Text(
              tr(
                '这里单独同步插件代码。迁移外观和托盘启动请用上方「上传 / 下载 Hub 配置」。账号与授权保留在本机。',
                'Code only. Use Hub upload or download for appearance and tray startup. Accounts and permissions stay local.',
              ),
            ),
            const SizedBox(height: 8),
            DirectoryPathRow(
              label: tr('本机目录', 'Local folder'),
              displayPath: service.target.path,
              directoryPath: service.target.path,
              enabled: local != null,
            ),
            if (backup != null)
              DirectoryPathRow(
                label: tr('上版备份', 'Previous version'),
                displayPath: backup,
                directoryPath: backup,
                enabled: true,
              ),
            if (busy && !confirming) const LinearProgressIndicator(),
            if (!hub.isWebDavReady)
              Text(tr('请先在同步中心启用 WebDAV。', 'Enable WebDAV in Sync Hub first.')),
            if (status != null)
              SelectableText(
                status!,
                style: TextStyle(
                  color: failed
                      ? theme.colorScheme.error
                      : theme.colorScheme.primary,
                ),
              ),
            const SizedBox(height: 12),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                OutlinedButton.icon(
                  onPressed: ready && local != null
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
          ],
        ),
      ),
    );
  }
}

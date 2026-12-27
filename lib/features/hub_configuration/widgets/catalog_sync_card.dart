import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../../common/agent_platforms.dart';
import '../../../common/app_locale.dart';
import '../../../common/app_theme.dart';
import '../../../common/package_time.dart';
import '../../../controllers/hub_controller.dart';
import '../../../features/antigravity_plugins/antigravity_plugins.dart';
import '../../../features/change_diff/change_diff.dart';
import '../../../features/skill_sync/skill_sync.dart';
import '../../../features/sync_status/sync_status.dart';
import '../../../webdav/webdav_sync_service.dart';
import '../../../widgets/hub_notice/hub_notice.dart';
import '../../../widgets/op_status/op_status.dart';
import '../../../widgets/sync_confirm/sync_confirm.dart';
import '../../../widgets/sync_resource_card_shell.dart';
import '../hub_configuration_session.dart';
import 'directory_path_row.dart';

class CatalogSyncCard extends StatelessWidget {
  const CatalogSyncCard({
    super.key,
    required this.onOpenMcpSettings,
    this.onInspectChanges,
  });

  final VoidCallback onOpenMcpSettings;
  final ValueChanged<DiffCompareMode>? onInspectChanges;

  Future<void> _run(
    BuildContext context,
    HubController hub,
    Future<void> Function() action,
  ) async {
    await action();
    if (!context.mounted) return;
    final msg = hub.lastMessage ?? tr('完成', 'Complete');
    final failed = msg.contains('失败') || msg.toLowerCase().contains('failed');
    showHubNotice(context, message: msg, ok: failed ? false : null);
  }

  @override
  Widget build(BuildContext context) {
    final counts = context.select<HubController, CursorItemCounts>(
      (h) => h.cursorItemCounts,
    );
    final supported = context.select<HubController, bool>(
      (h) => h.isDesktopSupported,
    );
    final webDavReady = context.select<HubController, bool>(
      (h) => h.isWebDavReady,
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
    final hubConfiguration =
        context.select<HubController, HubConfigurationSession>(
          (h) => h.hubConfiguration,
        );
    final syncAttempts = context.select<HubController, LastSyncAttemptStore>(
      (h) => h.syncAttempts,
    );
    final hub = context.read<HubController>();
    final theme = Theme.of(context);
    final semantic = AppSemanticColors.of(context);
    final cloudStyle = OutlinedButton.styleFrom(
      minimumSize: const Size(0, 30),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
    );

    return ListenableBuilder(
      listenable: Listenable.merge([
        webDavSync,
        skillSync,
        antigravityPlugins,
        hubConfiguration,
        syncAttempts,
      ]),
      builder: (context, _) {
        final busy = hub.isSyncBusy;
        return SyncResourceCardShell(
          icon: Icons.hub_outlined,
          title: tr('MCP 清单', 'MCP Catalog'),
          padding: const EdgeInsets.fromLTRB(16, 14, 16, 8),
          badges: [
            CursorCountChip(
              count: counts.mcp,
              tooltip: tr(
                'Antigravity 中已有 ${counts.mcp} 个 MCP',
                '${counts.mcp} MCPs in Antigravity',
              ),
            ),
          ],
          subtitle: SyncAttemptStatus(
            attempt: hub.syncAttempts.get(LastSyncAttemptKeys.catalog),
            versionLabel: supported && webDavReady
                ? currentPackageVersionLabel(hub.webDavSync.catalogUploadedAt)
                : null,
            syncing: busy && hub.isWebDavSyncing,
            unavailableLabel: !supported
                ? tr(
                    '当前平台不支持写入 MCP 配置',
                    'Writing MCP configuration is not supported on this platform',
                  )
                : (webDavReady
                      ? null
                      : tr(
                          'WebDAV 尚未就绪，仍可本地写入客户端配置',
                          'WebDAV is not ready; client configuration can still be updated',
                        )),
          ),
          actions: Wrap(
            spacing: 8,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              FilledButton.icon(
                onPressed: !supported || busy
                    ? null
                    : () async {
                        final confirmed = await confirmWriteToClients(context);
                        if (!confirmed || !context.mounted) return;
                        final result = await hub.configureAllClients();
                        if (!context.mounted) return;
                        showHubNotice(
                          context,
                          message: result.message,
                          ok: result.ok,
                        );
                      },
                icon: const Icon(Icons.install_desktop_outlined, size: 16),
                label: Text(tr('写入客户端', 'Write to Clients')),
              ),
              OutlinedButton.icon(
                onPressed: onOpenMcpSettings,
                icon: const Icon(Icons.tune_outlined, size: 16),
                label: Text(tr('管理 MCP 服务', 'Manage MCP Servers')),
              ),
            ],
          ),
          secondaryStrip: Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
            decoration: BoxDecoration(
              color: semantic.subtleBg,
              borderRadius: BorderRadius.circular(AppRadius.md),
              border: Border.all(color: semantic.hairline),
            ),
            child: Wrap(
              spacing: 6,
              runSpacing: 6,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text(tr('云端：', 'Cloud:'), style: theme.textTheme.labelSmall),
                OutlinedButton.icon(
                  style: cloudStyle,
                  onPressed: !supported || !webDavReady || busy
                      ? null
                      : () async {
                          final confirmed = await confirmCatalogReplace(
                            context,
                            loadRemoteUploadedAt:
                                hub.peekRemoteCatalogUploadedAt,
                          );
                          if (!confirmed || !context.mounted) return;
                          await _run(context, hub, hub.pullWebDavNow);
                        },
                  icon: const Icon(Icons.cloud_download_outlined, size: 15),
                  label: Text(tr('下载', 'Download')),
                ),
                OutlinedButton.icon(
                  style: cloudStyle,
                  onPressed: !supported || !webDavReady || busy
                      ? null
                      : () async {
                          final confirmed = await confirmCatalogMerge(context);
                          if (!confirmed || !context.mounted) return;
                          await _run(context, hub, hub.mergeWebDavNow);
                        },
                  icon: const Icon(Icons.merge_outlined, size: 15),
                  label: Text(tr('合并', 'Merge')),
                ),
                OutlinedButton.icon(
                  style: cloudStyle,
                  onPressed: !supported || !webDavReady || busy
                      ? null
                      : () async {
                          final confirmed = await confirmRemoteOverwrite(
                            context,
                            scope: tr('MCP 清单', 'Catalog'),
                            onInspectChanges: onInspectChanges == null
                                ? null
                                : () => onInspectChanges!(
                                    DiffCompareMode.uncommitted,
                                  ),
                          );
                          if (!confirmed || !context.mounted) return;
                          await _run(context, hub, hub.pushWebDavNow);
                        },
                  icon: const Icon(Icons.cloud_upload_outlined, size: 15),
                  label: Text(tr('上传', 'Upload')),
                ),
              ],
            ),
          ),
          statusBar: OpStatusBar(
            progress: hub.isWebDavSyncing ? hub.webDavSync.progress : null,
            errorMessage: busy ? null : hub.webDavSync.lastError,
          ),
          footer: ExpansionTile(
            tilePadding: EdgeInsets.zero,
            childrenPadding: const EdgeInsets.only(bottom: 6),
            title: Text(
              tr('查看配置目录', 'View Configuration Directories'),
              style: theme.textTheme.labelLarge,
            ),
            children: [
              for (final platform in AgentPlatforms.mcpConfigurable)
                DirectoryPathRow(
                  label: platform.label,
                  displayPath: platform.mcpConfigFilePath,
                  directoryPath: platform.mcpConfigDirectoryPath,
                  enabled: supported,
                ),
            ],
          ),
        );
      },
    );
  }
}

Future<bool> confirmWriteToClients(BuildContext context) async {
  return await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: Text(tr('确认写入客户端？', 'Write to clients?')),
          content: Text(
            tr(
              '这会把当前 MCP 清单写入已登记的客户端配置。\n\n'
                  '同名 MCP 会被更新，客户端里其他非 Hub 管理的服务会保留。',
              'This will write the current MCP Catalog to registered client configurations.\n\n'
                  'MCPs with matching names will be updated; other client-managed services will be preserved.',
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: Text(tr('取消', 'Cancel')),
            ),
            FilledButton(
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: Text(tr('确认写入', 'Confirm write')),
            ),
          ],
        ),
      ) ??
      false;
}

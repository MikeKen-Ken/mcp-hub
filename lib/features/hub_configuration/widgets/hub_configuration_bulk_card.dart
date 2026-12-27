import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../../common/app_locale.dart';
import '../../../common/app_theme.dart';
import '../../../common/package_time.dart';
import '../../../controllers/hub_controller.dart';
import '../../../features/antigravity_plugins/antigravity_plugins.dart';
import '../../../features/change_diff/change_diff.dart';
import '../../../features/skill_sync/skill_sync.dart';
import '../../../services/mcp_paths.dart';
import '../../../webdav/webdav_sync_service.dart';
import '../../../widgets/hub_notice/hub_notice.dart';
import '../../../widgets/op_status/op_status.dart';
import '../../../widgets/sync_confirm/sync_confirm.dart';
import '../hub_configuration_session.dart';
import 'directory_path_row.dart';

/// 同步中心顶部的批量同步卡片：按 ADR 0004 分为「云端同步」与「本机落地与分发」两区。
class HubConfigurationBulkCard extends StatelessWidget {
  const HubConfigurationBulkCard({super.key, this.onInspectChanges});

  final ValueChanged<DiffCompareMode>? onInspectChanges;

  Future<void> _run(
    BuildContext context,
    Future<({bool ok, String message})> Function() action,
  ) async {
    final result = await action();
    if (!context.mounted) return;
    showHubNotice(context, message: result.message, ok: result.ok);
  }

  @override
  Widget build(BuildContext context) {
    final supported = context.select<HubController, bool>(
      (h) => h.isDesktopSupported,
    );
    final webDavReady = context.select<HubController, bool>(
      (h) => h.isWebDavReady,
    );
    final missingEnvKey = context.select<HubController, String>((h) {
      final buf = StringBuffer();
      for (final s in h.servers) {
        if (s.builtIn) continue;
        for (final name in s.requiredEnvNames) {
          if ((s.env[name] ?? '').isEmpty) {
            buf.write('${s.id}\x00${s.name}\x00$name\n');
          }
        }
      }
      return buf.toString();
    });
    assert(missingEnvKey.isNotEmpty || missingEnvKey.isEmpty);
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
        final busy = hub.isSyncBusy;

        final cloudZone = _SyncActionZone(
          icon: Icons.cloud_sync_outlined,
          title: tr('云端同步', 'Cloud Sync'),
          subtitle: tr(
            'WebDAV 云端 ↔ 本机（清单即时生效，资源先入缓存）',
            'WebDAV Remote ↔ Local (Catalog is live; resources stage in cache)',
          ),
          child: Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              FilledButton.tonalIcon(
                onPressed: !supported || !webDavReady || busy
                    ? null
                    : () async {
                        final confirmed =
                            await confirmHubConfigurationDownload(
                              context,
                              loadCatalogUploadedAt:
                                  hub.peekRemoteCatalogUploadedAt,
                              folderPackages: [
                                for (final resource in AgentResourceKind.values)
                                  RemotePackageDateQuery(
                                    label: resource.label,
                                    load: () =>
                                        hub.peekRemoteResourceUploadedAt(
                                          resource,
                                        ),
                                  ),
                                RemotePackageDateQuery(
                                  label: tr(
                                    'Antigravity 插件与配置',
                                    'Antigravity Plugins & Config',
                                  ),
                                  load: hub
                                      .antigravityPlugins
                                      .peekRemoteUploadedAt,
                                ),
                              ],
                            );
                        if (!confirmed || !context.mounted) return;
                        await _run(context, () async {
                          final result = await hub.hubConfiguration.download();
                          return (ok: result.ok, message: result.message);
                        });
                      },
                icon: const Icon(Icons.cloud_download_outlined, size: 16),
                label: Text(tr('下载 Hub 配置', 'Download Hub configuration')),
              ),
              OutlinedButton.icon(
                onPressed: !supported || !webDavReady || busy
                    ? null
                    : () async {
                        final confirmed = await confirmHubConfigurationMerge(
                          context,
                        );
                        if (!confirmed || !context.mounted) return;
                        await _run(context, () async {
                          final result = await hub.hubConfiguration.merge();
                          return (ok: result.ok, message: result.message);
                        });
                      },
                icon: const Icon(Icons.merge_outlined, size: 16),
                label: Text(tr('合并 Hub 配置', 'Merge Hub configuration')),
              ),
              OutlinedButton.icon(
                onPressed: !supported || !webDavReady || busy
                    ? null
                    : () async {
                        final confirmed = await confirmRemoteOverwrite(
                          context,
                          scope: tr(
                            'Hub 配置、服务开关和路径、客户端资源、Antigravity 和 Codex 插件。环境变量只传名称。命令参数、URL 和文件内容会原样上传，请先确认没有写入密钥。',
                            'Hub settings, service flags and paths, client files, Antigravity and Codex plugins. Only environment names are sent. Check arguments, URLs and files for secrets.',
                          ),
                          onInspectChanges: onInspectChanges == null
                              ? null
                              : () => onInspectChanges!(
                                  DiffCompareMode.uncommitted,
                                ),
                          loadWarningBanner: () async {
                            final remoteCatAt = await hub
                                .peekRemoteCatalogUploadedAt();
                            final localCatAt = hub.webDavSync.catalogUploadedAt;
                            if (remoteCatAt != null &&
                                (localCatAt == null ||
                                    remoteCatAt.isAfter(localCatAt))) {
                              return tr(
                                '远端 MCP 清单似乎比本机更新（${formatPackageTime(remoteCatAt)}），建议先点「合并 Hub 配置」再上传。',
                                'Remote Catalog appears newer (${formatPackageTime(remoteCatAt)}). Consider running “Merge Hub configuration” before uploading.',
                              );
                            }
                            return null;
                          },
                        );
                        if (!confirmed || !context.mounted) return;
                        await _run(context, () async {
                          final result = await hub.hubConfiguration.upload();
                          return (ok: result.ok, message: result.message);
                        });
                      },
                icon: const Icon(Icons.cloud_upload_outlined, size: 16),
                label: Text(tr('上传 Hub 配置', 'Upload Hub configuration')),
              ),
            ],
          ),
        );

        final localZone = _SyncActionZone(
          icon: Icons.devices_outlined,
          title: tr('本机落地与分发', 'Local Apply & Distribute'),
          subtitle: tr(
            '本地缓存 → ~/.gemini → Cursor / Codex / OpenCode',
            'Local cache → ~/.gemini → Cursor / Codex / OpenCode',
          ),
          child: Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              FilledButton.icon(
                onPressed: !supported || busy
                    ? null
                    : () async {
                        final confirmed = await confirmFolderResourcesApply(
                          context,
                          onInspectChanges: onInspectChanges == null
                              ? null
                              : () => onInspectChanges!(
                                  DiffCompareMode.pendingApply,
                                ),
                        );
                        if (!confirmed || !context.mounted) return;
                        await _run(context, () async {
                          final result = await hub.applyAllResourcesFromCache();
                          return (ok: result.ok, message: result.message);
                        });
                      },
                icon: const Icon(Icons.install_desktop_outlined, size: 16),
                label: Text(tr('应用文件夹资源', 'Apply Folder resources')),
              ),
              FilledButton.tonalIcon(
                onPressed: !supported || busy
                    ? null
                    : () => _run(context, () async {
                        final result = await hub
                            .convertAllResourcesFromCursor();
                        return (ok: result.ok, message: result.message);
                      }),
                icon: const Icon(Icons.transform_outlined, size: 16),
                label: Text(tr('转换文件夹资源', 'Convert Folder resources')),
              ),
            ],
          ),
        );

        return Card(
          clipBehavior: Clip.antiAlias,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 14, 16, 8),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  tr('批量同步与分发', 'Bulk Sync & Distribute'),
                  style: theme.textTheme.titleMedium,
                ),
                const SizedBox(height: 2),
                Text(
                  tr(
                    '按操作域拆分为云端同步与本机落地分发：清单下载与合并直接生效，文件夹资源先入缓存再按需应用与转换。',
                    'Organized into Cloud Sync and Local Apply & Distribute: Catalog download/merge is live; Folder resources stage in cache before apply and conversion.',
                  ),
                  style: theme.textTheme.bodySmall,
                ),
                const SizedBox(height: 14),
                LayoutBuilder(
                  builder: (context, constraints) {
                    if (constraints.maxWidth >= 780) {
                      return Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Expanded(flex: 6, child: cloudZone),
                          const SizedBox(width: 12),
                          Expanded(flex: 5, child: localZone),
                        ],
                      );
                    }
                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        cloudZone,
                        const SizedBox(height: 10),
                        localZone,
                      ],
                    );
                  },
                ),
                OpStatusBar(
                  progress: hub.hubConfiguration.busy
                      ? (hub.isWebDavSyncing
                            ? hub.webDavSync.progress
                            : (hub.skillSync.status == SkillSyncStatus.syncing
                                  ? hub.skillSync.progress
                                  : (hub.antigravityPlugins.status ==
                                            SkillSyncStatus.syncing
                                        ? hub.antigravityPlugins.progress
                                        : null)))
                      : (hub.skillSync.status == SkillSyncStatus.syncing &&
                                hub.skillSync.lastResource == null
                            ? hub.skillSync.progress
                            : null),
                  errorMessage: busy
                      ? null
                      : [
                          if (hub.webDavSync.status == CatalogSyncStatus.error)
                            hub.webDavSync.lastError,
                          hub.skillSync.failureFor(null),
                        ].whereType<String>().join('\n'),
                ),
                const SizedBox(height: 10),
                const Divider(),
                Text(
                  tr(
                    '上传和下载包含 Hub 偏好、客户端资源和插件。WebDAV 设置与 MCP 环境变量值保留在本机。合并仅处理原有清单与资源。',
                    'Upload and download include preferences, client files and plugins. WebDAV and environment values stay local. Merge handles only the original catalog and resources.',
                  ),
                  style: theme.textTheme.bodySmall,
                ),
                for (final server in hub.servers.where((s) => !s.builtIn))
                  for (final name in server.requiredEnvNames)
                    if ((server.env[name] ?? '').isEmpty)
                      TextButton(
                        onPressed: busy
                            ? null
                            : () async {
                                final value = await showDialog<String>(
                                  context: context,
                                  builder: (_) => LocalVariableDialog(
                                    label: '${server.name} · $name',
                                  ),
                                );
                                if (value == null ||
                                    value.isEmpty ||
                                    !context.mounted) {
                                  return;
                                }
                                try {
                                  await hub.saveLocalVariable(
                                    server.id,
                                    name,
                                    value,
                                  );
                                } catch (_) {
                                  if (context.mounted) {
                                    showHubNotice(
                                      context,
                                      message: tr(
                                        '保存失败，请重试',
                                        'Could not save',
                                      ),
                                      ok: false,
                                    );
                                  }
                                }
                              },
                        child: Text(
                          '${tr("本机待填写", "Missing locally")} · ${server.name} · $name',
                        ),
                      ),
                ExpansionTile(
                  tilePadding: EdgeInsets.zero,
                  childrenPadding: const EdgeInsets.only(bottom: 6),
                  title: Text(
                    tr('查看缓存目录', 'View Cache Directories'),
                    style: theme.textTheme.labelLarge,
                  ),
                  children: [
                    DirectoryPathRow(
                      label: tr('Skill 缓存根目录', 'Skill cache root'),
                      displayPath: McpPaths.skillsCacheRoot,
                      directoryPath: McpPaths.skillsCacheRoot,
                      enabled: supported,
                    ),
                    DirectoryPathRow(
                      label: tr('其他资源缓存根目录', 'Other resource cache root'),
                      displayPath: McpPaths.agentResourcesCacheRoot,
                      directoryPath: McpPaths.agentResourcesCacheRoot,
                      enabled: supported,
                    ),
                  ],
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

class _SyncActionZone extends StatelessWidget {
  const _SyncActionZone({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.child,
  });

  final IconData icon;
  final String title;
  final String subtitle;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final semantic = AppSemanticColors.of(context);
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: semantic.subtleBg,
        borderRadius: BorderRadius.circular(AppRadius.md),
        border: Border.all(color: semantic.hairline),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(icon, size: 16, color: scheme.primary),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  title,
                  style: theme.textTheme.titleSmall,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          Text(subtitle, style: theme.textTheme.bodySmall),
          const SizedBox(height: 10),
          child,
        ],
      ),
    );
  }
}

Future<bool> confirmFolderResourcesApply(
  BuildContext context, {
  VoidCallback? onInspectChanges,
}) async {
  return await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: Text(tr('确认应用文件夹资源？', 'Apply Folder resources?')),
          content: Text(
            tr(
              '这会把缓存中的文件夹资源与 Antigravity 插件/配置全量覆盖应用到 ~/.gemini。\n\n'
                  '缓存中缺失的本地对应 Skill、Hook、配置项与插件目录（含市场/外部插件）都会被清理删除；已保留插件内的 node_modules/.data 以及本机二进制、凭据与主机名会保留。\n\n'
                  '此操作不会把 MCP 清单写入客户端配置；如需写入 MCP 请使用「写入客户端」。\n\n'
                  '此操作也不会自动转换 Cursor / Codex / OpenCode；如需分发请使用「转换文件夹资源」。',
              'This will mirror-overwrite the cached Folder resources and Antigravity plugins/config into ~/.gemini.\n\n'
                  'Local Skills, Hooks, config entries, and plugin directories missing from the cache (including marketplace/external plugins) will be deleted; node_modules/.data inside kept plugins, binaries, credentials, and hostnames are preserved.\n\n'
                  'This does not write the Catalog into Client MCP config. Use Write to Clients for MCP.\n\n'
                  'This does not convert downstream clients; use Convert Folder resources when needed.',
            ),
          ),
          actions: [
            if (onInspectChanges != null)
              TextButton.icon(
                onPressed: () {
                  Navigator.of(dialogContext).pop(false);
                  onInspectChanges();
                },
                icon: const Icon(Icons.difference_outlined, size: 16),
                label: Text(tr('查看详细变更', 'Inspect changes')),
              ),
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: Text(tr('取消', 'Cancel')),
            ),
            FilledButton(
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: Text(tr('确认应用', 'Confirm apply')),
            ),
          ],
        ),
      ) ??
      false;
}

class LocalVariableDialog extends StatefulWidget {
  const LocalVariableDialog({super.key, required this.label});
  final String label;
  @override
  State<LocalVariableDialog> createState() => _LocalVariableState();
}

class _LocalVariableState extends State<LocalVariableDialog> {
  final field = TextEditingController();
  @override
  void dispose() {
    field.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(widget.label),
    content: TextField(
      controller: field,
      autofocus: true,
      obscureText: true,
      enableSuggestions: false,
      autocorrect: false,
      decoration: InputDecoration(
        labelText: tr('只保存到本机', 'Save on this device only'),
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: Text(tr('取消', 'Cancel')),
      ),
      FilledButton(
        onPressed: () => Navigator.pop(context, field.text),
        child: Text(tr('保存', 'Save')),
      ),
    ],
  );
}

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../../common/app_locale.dart';
import '../../../common/app_theme.dart';
import '../../../common/package_time.dart';
import '../../../controllers/hub_controller.dart';
import '../../../features/change_diff/change_diff.dart';
import '../../../features/skill_sync/skill_sync.dart';
import '../../../services/mcp_paths.dart';
import '../../../webdav/webdav_sync_service.dart';
import '../../../widgets/hub_notice/hub_notice.dart';
import '../../../widgets/op_status/op_status.dart';
import '../../../widgets/sync_confirm/sync_confirm.dart';
import 'directory_path_row.dart';

/// 同步中心顶部的三步可视化工作流卡片：云端同步 → 应用到本地（Cursor）→ 分发全平台。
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
    final hub = context.watch<HubController>();
    final supported = hub.isDesktopSupported;
    final webDavReady = hub.isWebDavReady;
    final busy = hub.isSyncBusy;

    final step1 = _PipelineStage(
      stepNumber: '1',
      title: tr('云端同步（WebDAV）', 'Cloud Sync (WebDAV)'),
      subtitle: tr('云端 ↔ 本地缓存', 'Remote ↔ Local cache'),
      child: Wrap(
        spacing: 6,
        runSpacing: 6,
        children: [
          FilledButton.tonalIcon(
            onPressed: !supported || !webDavReady || busy
                ? null
                : () async {
                    final confirmed = await confirmHubConfigurationDownload(
                      context,
                      loadCatalogUploadedAt: hub.peekRemoteCatalogUploadedAt,
                      folderPackages: [
                        for (final resource in AgentResourceKind.values)
                          RemotePackageDateQuery(
                            label: resource.label,
                            load: () =>
                                hub.peekRemoteResourceUploadedAt(resource),
                          ),
                        RemotePackageDateQuery(
                          label: tr(
                            'Antigravity 插件与配置',
                            'Antigravity Plugins & Config',
                          ),
                          load: hub.antigravityPlugins.peekRemoteUploadedAt,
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
                          : () =>
                                onInspectChanges!(DiffCompareMode.uncommitted),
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

    final step2 = _PipelineStage(
      stepNumber: '2',
      title: tr('应用到本地（Antigravity）', 'Apply Locally (Antigravity)'),
      subtitle: tr('本地缓存 → ~/.gemini', 'Cache → ~/.gemini'),
      child: FilledButton.icon(
        onPressed: !supported || busy
            ? null
            : () async {
                final confirmed = await confirmFolderResourcesApply(
                  context,
                  onInspectChanges: onInspectChanges == null
                      ? null
                      : () => onInspectChanges!(DiffCompareMode.pendingApply),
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
    );

    final step3 = _PipelineStage(
      stepNumber: '3',
      title: tr('分发全平台', 'Distribute to Clients'),
      subtitle: tr(
        'Antigravity → Cursor / Codex / OpenCode 等',
        'Antigravity → Cursor / Codex / OpenCode',
      ),
      child: FilledButton.icon(
        onPressed: !supported || busy
            ? null
            : () => _run(context, () async {
                final result = await hub.convertAllResourcesFromCursor();
                return (ok: result.ok, message: result.message);
              }),
        icon: const Icon(Icons.transform_outlined, size: 16),
        label: Text(tr('转换文件夹资源', 'Convert Folder resources')),
      ),
    );

    return Card(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        tr('三步批量同步流程', 'Three-Step Sync Pipeline'),
                        style: Theme.of(context).textTheme.titleMedium,
                      ),
                      const SizedBox(height: 2),
                      Text(
                        tr(
                          '第 1 步同步 MCP 清单与文件夹资源缓存；第 2、3 步将文件夹资源落地到 Antigravity 并分发给其他客户端。',
                          'Step 1 syncs Catalog & Folder caches; Steps 2–3 apply Folder resources to Antigravity (~/.gemini) and distribute across clients.',
                        ),
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                    ],
                  ),
                ),
              ],
            ),
            const SizedBox(height: 14),
            LayoutBuilder(
              builder: (context, constraints) {
                if (constraints.maxWidth >= 780) {
                  return IntrinsicHeight(
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Expanded(flex: 5, child: step1),
                        const _PipelineArrow(horizontal: true),
                        Expanded(flex: 3, child: step2),
                        const _PipelineArrow(horizontal: true),
                        Expanded(flex: 3, child: step3),
                      ],
                    ),
                  );
                }
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    step1,
                    const _PipelineArrow(horizontal: false),
                    step2,
                    const _PipelineArrow(horizontal: false),
                    step3,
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
              style: Theme.of(context).textTheme.bodySmall,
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
                                  message: tr('保存失败，请重试', 'Could not save'),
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
                style: Theme.of(context).textTheme.labelLarge,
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
  }
}

class _PipelineStage extends StatelessWidget {
  const _PipelineStage({
    required this.stepNumber,
    required this.title,
    required this.subtitle,
    required this.child,
  });

  final String stepNumber;
  final String title;
  final String subtitle;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: AppTheme.subtleBg(context),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: AppTheme.hairline(context)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 20,
                height: 20,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: scheme.primaryContainer,
                  borderRadius: BorderRadius.circular(6),
                ),
                child: Text(
                  stepNumber,
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: scheme.onPrimaryContainer,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              const SizedBox(width: 8),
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

class _PipelineArrow extends StatelessWidget {
  const _PipelineArrow({required this.horizontal});

  final bool horizontal;

  @override
  Widget build(BuildContext context) {
    final color = Theme.of(
      context,
    ).colorScheme.onSurfaceVariant.withValues(alpha: 0.45);
    return Padding(
      padding: EdgeInsets.symmetric(
        horizontal: horizontal ? 4 : 0,
        vertical: horizontal ? 0 : 4,
      ),
      child: Center(
        child: Icon(
          horizontal ? Icons.arrow_forward : Icons.arrow_downward,
          size: 16,
          color: color,
        ),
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

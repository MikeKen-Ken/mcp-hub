import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../../common/app_locale.dart';
import '../../../common/app_theme.dart';
import '../../../controllers/hub_controller.dart';
import '../../../features/antigravity_plugins/antigravity_plugins.dart';
import '../../../features/change_diff/change_diff.dart';
import '../../../features/operation_logs/operation_logs.dart';
import '../../../features/skill_sync/skill_sync.dart';
import '../../../features/sync_status/sync_status.dart';
import '../../../services/mcp_paths.dart';
import '../../codex_tweaks/codex_tweaks_card.dart';
import '../../codex_tweaks/codex_tweaks_sync.dart';
import 'catalog_sync_card.dart';
import 'folder_resource_sync_card.dart';
import 'hub_configuration_bulk_card.dart';

/// 「同步中心」主视图：紧凑状态概览条 + 批量同步区 + MCP 清单 + 默认折叠的单项资源与插件明细。
class SyncHubView extends StatelessWidget {
  const SyncHubView({
    super.key,
    required this.onOpenMcp,
    required this.onOpenLogs,
    required this.onOpenWebDavSettings,
    this.onOpenChanges,
  });

  final VoidCallback onOpenMcp;
  final VoidCallback onOpenLogs;
  final VoidCallback onOpenWebDavSettings;
  final ValueChanged<DiffCompareMode>? onOpenChanges;

  static const _activeResources = [
    AgentResourceKind.skill,
    AgentResourceKind.rule,
    AgentResourceKind.hook,
  ];

  @override
  Widget build(BuildContext context) {
    final serverCount = context.select<HubController, int>(
      (hub) => hub.servers.length,
    );
    final counts = context.select<HubController, CursorItemCounts>(
      (hub) => hub.cursorItemCounts,
    );
    final operationLogs = context.select<HubController, OperationLogStore>(
      (hub) => hub.operationLogs,
    );
    final webDavReady = context.select<HubController, bool>(
      (hub) => hub.isWebDavReady,
    );
    final uncommittedChangeCount = context.select<HubController, int>(
      (hub) => hub.uncommittedChangeCount,
    );
    final refreshCounts = context.read<HubController>().refreshCursorItemCounts;
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final semantic = AppSemanticColors.of(context);
    final hasCodexTweaks = CodexTweaksSync.windowsRoot() != null;

    return Align(
      alignment: Alignment.topCenter,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 1120),
        child: ListView(
          padding: const EdgeInsets.fromLTRB(28, 22, 28, 32),
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        tr('同步中心', 'Sync Hub'),
                        style: theme.textTheme.headlineSmall,
                      ),
                      const SizedBox(height: 4),
                      Text(
                        tr(
                          '管理 MCP 清单与 Skill / Rule / Hook 的云端同步、本地应用及跨客户端转换。',
                          'Manage cloud sync, local apply, and cross-client conversion for Catalog and Folder resources.',
                        ),
                        style: theme.textTheme.bodySmall,
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 12),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    if (onOpenChanges != null)
                      OutlinedButton.icon(
                        onPressed: () =>
                            onOpenChanges!(DiffCompareMode.uncommitted),
                        icon: const Icon(Icons.difference_outlined, size: 16),
                        label: Text(
                          uncommittedChangeCount > 0
                              ? tr(
                                  '变更对比 ($uncommittedChangeCount)',
                                  'Changes ($uncommittedChangeCount)',
                                )
                              : tr('变更对比', 'Changes'),
                          style: AppTypography.tabularFigures(
                            theme.textTheme.labelLarge!,
                          ),
                        ),
                      ),
                    OutlinedButton.icon(
                      onPressed: refreshCounts,
                      icon: const Icon(Icons.refresh, size: 16),
                      label: Text(tr('刷新计数', 'Refresh')),
                    ),
                  ],
                ),
              ],
            ),
            const SizedBox(height: 14),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              decoration: BoxDecoration(
                color: semantic.cardBg,
                borderRadius: BorderRadius.circular(AppRadius.lg),
                border: Border.all(color: semantic.hairline),
              ),
              child: Wrap(
                spacing: 8,
                runSpacing: 6,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  _OverviewPill(
                    icon: Icons.dns_outlined,
                    label: tr(
                      'MCP $serverCount · 已写 ${counts.mcp}',
                      'MCP $serverCount · ${counts.mcp} written',
                    ),
                    accentColor: scheme.primary,
                    onTap: onOpenMcp,
                  ),
                  _OverviewPill(
                    icon: Icons.layers_outlined,
                    label:
                        'Skill ${counts.forResource(AgentResourceKind.skill)} · Rule ${counts.forResource(AgentResourceKind.rule)} · Hook ${counts.forResource(AgentResourceKind.hook)}',
                    accentColor: scheme.primary,
                  ),
                  _OverviewPill(
                    icon: Icons.cloud_done_outlined,
                    label: webDavReady
                        ? tr('WebDAV 已就绪', 'WebDAV Ready')
                        : tr('WebDAV 未启用', 'WebDAV Not set'),
                    accentColor: webDavReady
                        ? semantic.success
                        : scheme.onSurfaceVariant,
                    onTap: onOpenWebDavSettings,
                  ),
                  ListenableBuilder(
                    listenable: operationLogs,
                    builder: (context, _) {
                      final latestLog = operationLogs.latest;
                      final activityColor = latestLog == null
                          ? scheme.onSurfaceVariant
                          : switch (latestLog.status) {
                              OperationLogStatus.success => semantic.success,
                              OperationLogStatus.partial => semantic.warning,
                              OperationLogStatus.failure => scheme.error,
                            };
                      final activityLabel = latestLog == null
                          ? tr('最近操作：暂无', 'Activity: None')
                          : '${latestLog.action} · ${latestLog.status.label}';
                      return _OverviewPill(
                        icon: Icons.history,
                        label: activityLabel,
                        accentColor: activityColor,
                        onTap: onOpenLogs,
                      );
                    },
                  ),
                ],
              ),
            ),
            const SizedBox(height: 16),
            HubConfigurationBulkCard(onInspectChanges: onOpenChanges),
            const SizedBox(height: 14),
            CatalogSyncCard(
              onOpenMcpSettings: onOpenMcp,
              onInspectChanges: onOpenChanges,
            ),
            const SizedBox(height: 14),
            Card(
              clipBehavior: Clip.antiAlias,
              child: ExpansionTile(
                initiallyExpanded: false,
                tilePadding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 4,
                ),
                childrenPadding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
                leading: Icon(
                  Icons.tune_outlined,
                  size: 18,
                  color: scheme.primary,
                ),
                title: Text(
                  tr('单项资源与插件明细', 'Per-Resource & Plugin Details'),
                  style: theme.textTheme.titleSmall,
                ),
                subtitle: Text(
                  hasCodexTweaks
                      ? tr(
                          'Skill · Rule · Hook · Antigravity 插件 · Codex Tweaks',
                          'Skills · Rules · Hooks · Antigravity Plugins · Codex Tweaks',
                        )
                      : tr(
                          'Skill · Rule · Hook · Antigravity 插件',
                          'Skills · Rules · Hooks · Antigravity Plugins',
                        ),
                  style: theme.textTheme.bodySmall,
                ),
                children: [
                  const SizedBox(height: 8),
                  LayoutBuilder(
                    builder: (context, constraints) {
                      final twoColumns = constraints.maxWidth >= 780;
                      final cardWidth = twoColumns
                          ? (constraints.maxWidth - 12) / 2
                          : constraints.maxWidth;
                      return Wrap(
                        spacing: 12,
                        runSpacing: 12,
                        children: [
                          for (final resource in _activeResources)
                            SizedBox(
                              width: cardWidth,
                              child: FolderResourceSyncCard(
                                resource: resource,
                                onInspectChanges: onOpenChanges,
                              ),
                            ),
                        ],
                      );
                    },
                  ),
                  const SizedBox(height: 12),
                  AntigravityPluginsSyncCard(onInspectChanges: onOpenChanges),
                  if (hasCodexTweaks) ...[
                    const SizedBox(height: 12),
                    const CodexTweaksCard(),
                  ],
                ],
              ),
            ),
            const SizedBox(height: 16),
            Text(
              tr(
                '数据目录：${McpPaths.hubDataRoot ?? "(不可用)"}',
                'Data directory: ${McpPaths.hubDataRoot ?? "(unavailable)"}',
              ),
              style: AppTypography.monoOf(
                context,
                fontSize: 11,
                color: scheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _OverviewPill extends StatelessWidget {
  const _OverviewPill({
    required this.icon,
    required this.label,
    required this.accentColor,
    this.onTap,
  });

  final IconData icon;
  final String label;
  final Color accentColor;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final semantic = AppSemanticColors.of(context);
    final pill = Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      decoration: BoxDecoration(
        color: semantic.subtleBg,
        borderRadius: BorderRadius.circular(AppRadius.sm),
        border: Border.all(color: semantic.hairline),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 14, color: accentColor),
          const SizedBox(width: 6),
          ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 260),
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: AppTypography.tabularFigures(
                theme.textTheme.labelMedium!.copyWith(
                  color: theme.colorScheme.onSurface,
                ),
              ),
            ),
          ),
          if (onTap != null) ...[
            const SizedBox(width: 4),
            Icon(
              Icons.chevron_right,
              size: 14,
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ],
        ],
      ),
    );

    if (onTap == null) return pill;
    return Material(
      color: Colors.transparent,
      borderRadius: BorderRadius.circular(AppRadius.sm),
      child: InkWell(
        borderRadius: BorderRadius.circular(AppRadius.sm),
        onTap: onTap,
        child: pill,
      ),
    );
  }
}

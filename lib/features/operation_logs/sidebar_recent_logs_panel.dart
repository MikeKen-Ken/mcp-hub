import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../common/app_locale.dart';
import '../../common/app_theme.dart';
import '../../widgets/hub_notice/hub_notice.dart';
import '../../widgets/status_badge.dart';
import 'operation_log_entry.dart';

/// 左侧边栏常驻「最近日志」面板：即时反馈最近多次操作的成败与摘要。
class SidebarRecentLogsPanel extends StatelessWidget {
  const SidebarRecentLogsPanel({
    super.key,
    required this.entries,
    required this.totalCount,
    required this.onOpenAll,
    this.maxItems = 8,
  });

  final List<OperationLogEntry> entries;
  final int totalCount;
  final VoidCallback onOpenAll;
  final int maxItems;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final semantic = AppSemanticColors.of(context);
    final visible = entries.take(maxItems).toList(growable: false);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 10, 8, 6),
          child: Row(
            children: [
              Icon(Icons.history, size: 14, color: scheme.onSurfaceVariant),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  tr('最近日志', 'Recent Logs'),
                  style: theme.textTheme.labelSmall?.copyWith(
                    fontWeight: FontWeight.w600,
                    color: scheme.onSurfaceVariant,
                  ),
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              InkWell(
                borderRadius: BorderRadius.circular(AppRadius.sm),
                onTap: onOpenAll,
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 6,
                    vertical: 3,
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        totalCount > 0
                            ? tr('全部 $totalCount', 'All $totalCount')
                            : tr('全部', 'All'),
                        style: AppTypography.tabularFigures(
                          theme.textTheme.labelSmall!,
                        ).copyWith(
                          color: scheme.primary,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(width: 2),
                      Icon(
                        Icons.chevron_right,
                        size: 14,
                        color: scheme.primary,
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
        Expanded(
          child: visible.isEmpty
              ? SingleChildScrollView(
                  child: Align(
                    alignment: Alignment.topCenter,
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(10, 2, 10, 10),
                      child: Container(
                        width: double.infinity,
                        padding: const EdgeInsets.all(10),
                        decoration: BoxDecoration(
                          color: semantic.subtleBg,
                          borderRadius: BorderRadius.circular(AppRadius.md),
                          border: Border.all(color: semantic.hairline),
                        ),
                        child: Text(
                          tr(
                            '暂无操作记录\n执行同步、应用或转换后会实时显示在这里',
                            'No activity yet.\nSync, apply, or convert results appear here.',
                          ),
                          style: theme.textTheme.bodySmall?.copyWith(
                            height: 1.4,
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                      ),
                    ),
                  ),
                )
              : ListView.separated(
                  padding: const EdgeInsets.fromLTRB(10, 2, 10, 10),
                  itemCount: visible.length,
                  separatorBuilder: (_, _) => const SizedBox(height: 6),
                  itemBuilder: (context, index) {
                    final entry = visible[index];
                    return _SidebarLogItem(
                      entry: entry,
                      isLatest: index == 0,
                      onTap: () => showOperationLogDetailDialog(
                        context,
                        entry,
                        onOpenAll: onOpenAll,
                      ),
                    );
                  },
                ),
        ),
      ],
    );
  }
}

class _SidebarLogItem extends StatelessWidget {
  const _SidebarLogItem({
    required this.entry,
    required this.isLatest,
    required this.onTap,
  });

  final OperationLogEntry entry;
  final bool isLatest;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final semantic = AppSemanticColors.of(context);
    final (icon, statusColor) = _statusStyle(context, entry.status);

    final summaryText = entry.summary.trim().isNotEmpty
        ? entry.summary.trim()
        : (entry.target?.trim().isNotEmpty == true
              ? entry.target!.trim()
              : entry.status.label);

    final metaItems = <String>[
      if (entry.target != null && entry.target!.trim().isNotEmpty)
        entry.target!.trim(),
      if (entry.formattedDuration != null) entry.formattedDuration!,
      if (entry.trigger == OperationLogTrigger.auto) entry.trigger.label,
    ];

    return Material(
      color: isLatest
          ? semantic.cardBg
          : semantic.cardBg.withValues(alpha: 0.65),
      borderRadius: BorderRadius.circular(AppRadius.md),
      child: InkWell(
        borderRadius: BorderRadius.circular(AppRadius.md),
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.fromLTRB(9, 7, 9, 7),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(AppRadius.md),
            border: Border.all(
              color: isLatest
                  ? statusColor.withValues(alpha: 0.45)
                  : semantic.hairline,
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(icon, size: 14, color: statusColor),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      entry.action,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.labelMedium?.copyWith(
                        fontWeight: isLatest
                            ? FontWeight.w600
                            : FontWeight.w500,
                        color: scheme.onSurface,
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                  Text(
                    _compactTime(entry.timestamp),
                    style: AppTypography.tabularFigures(
                      theme.textTheme.labelSmall!,
                    ).copyWith(color: scheme.onSurfaceVariant),
                  ),
                ],
              ),
              const SizedBox(height: 3),
              Text(
                summaryText,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodySmall?.copyWith(
                  height: 1.35,
                  color: scheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 4),
              Row(
                children: [
                  Text(
                    entry.status.label,
                    style: theme.textTheme.labelSmall?.copyWith(
                      fontWeight: FontWeight.w600,
                      color: statusColor,
                    ),
                  ),
                  if (metaItems.isNotEmpty)
                    Expanded(
                      child: Text(
                        ' · ${metaItems.join(' · ')}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: AppTypography.tabularFigures(
                          theme.textTheme.labelSmall!,
                        ).copyWith(color: scheme.onSurfaceVariant),
                      ),
                    ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 弹出单条操作日志的完整详情框，支持直接复制与跳转到日志中心。
Future<void> showOperationLogDetailDialog(
  BuildContext context,
  OperationLogEntry entry, {
  VoidCallback? onOpenAll,
}) {
  final (icon, statusColor) = _statusStyle(context, entry.status);
  final theme = Theme.of(context);
  final scheme = theme.colorScheme;
  final semantic = AppSemanticColors.of(context);
  final titleText = entry.target == null || entry.target!.trim().isEmpty
      ? entry.action
      : '${entry.action} · ${entry.target}';
  final metaParts = <String>[
    entry.formattedTime,
    entry.category.label,
    if (entry.trigger == OperationLogTrigger.auto) entry.trigger.label,
    if (entry.formattedDuration != null) entry.formattedDuration!,
    ...entry.metricChips,
  ];
  final detailText = entry.detail.trim().isEmpty
      ? entry.summary
      : entry.detail.trim();

  return showDialog<void>(
    context: context,
    builder: (dialogContext) {
      return AlertDialog(
        title: Row(
          children: [
            Icon(icon, size: 20, color: statusColor),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                titleText,
                style: theme.textTheme.titleMedium,
                overflow: TextOverflow.ellipsis,
                maxLines: 2,
              ),
            ),
            const SizedBox(width: 8),
            StatusBadge(
              label: entry.status.label,
              active: entry.status == OperationLogStatus.success,
              error: entry.status == OperationLogStatus.failure,
              tonal: entry.status == OperationLogStatus.partial,
            ),
          ],
        ),
        content: SizedBox(
          width: 500,
          child: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  metaParts.join(' · '),
                  style: AppTypography.tabularFigures(
                    theme.textTheme.labelSmall!,
                  ).copyWith(color: scheme.onSurfaceVariant),
                ),
                const SizedBox(height: 10),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: semantic.subtleBg,
                    borderRadius: BorderRadius.circular(AppRadius.md),
                    border: Border.all(
                      color: semantic.hairline,
                    ),
                  ),
                  child: SelectableText(
                    detailText,
                    style: AppTypography.monoOf(
                      dialogContext,
                      fontSize: 12,
                      height: 1.45,
                      color: scheme.onSurface,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
        actions: [
          if (onOpenAll != null)
            TextButton(
              onPressed: () {
                Navigator.of(dialogContext).pop();
                onOpenAll();
              },
              child: Text(tr('查看全部日志', 'View all logs')),
            ),
          TextButton.icon(
            onPressed: () {
              Clipboard.setData(ClipboardData(text: entry.toPlainText()));
              showHubNotice(
                dialogContext,
                message: tr('已复制该条日志详情', 'Log entry copied'),
                ok: true,
              );
            },
            icon: const Icon(Icons.copy_outlined, size: 17),
            label: Text(tr('复制详情', 'Copy details')),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: Text(tr('关闭', 'Close')),
          ),
        ],
      );
    },
  );
}

(IconData, Color) _statusStyle(
  BuildContext context,
  OperationLogStatus status,
) {
  final scheme = Theme.of(context).colorScheme;
  final semantic = AppSemanticColors.of(context);
  return switch (status) {
    OperationLogStatus.success => (
      Icons.check_circle_rounded,
      semantic.success,
    ),
    OperationLogStatus.partial => (
      Icons.warning_amber_rounded,
      semantic.warning,
    ),
    OperationLogStatus.failure => (Icons.error_rounded, scheme.error),
  };
}

String _compactTime(DateTime timestamp) {
  final local = timestamp.toLocal();
  final now = DateTime.now();
  String two(int n) => n.toString().padLeft(2, '0');
  final isToday =
      local.year == now.year &&
      local.month == now.month &&
      local.day == now.day;
  if (isToday) {
    return '${two(local.hour)}:${two(local.minute)}:${two(local.second)}';
  }
  return '${two(local.month)}-${two(local.day)} ${two(local.hour)}:${two(local.minute)}';
}

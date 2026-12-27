import 'package:flutter/material.dart';

import '../app_brand.dart';
import '../common/app_locale.dart';
import '../common/app_motion.dart';
import '../common/app_theme.dart';
import '../common/app_theme_mode.dart';
import '../features/app_update/app_update_screen.dart';
import '../features/operation_logs/operation_logs.dart';

enum HubDestination {
  sync,
  changes,
  mcp,
  logs,
  settings;

  String get label => switch (this) {
    HubDestination.sync => tr('同步中心', 'Sync Hub'),
    HubDestination.changes => tr('变更对比', 'Changes'),
    HubDestination.mcp => tr('MCP 服务', 'MCP Servers'),
    HubDestination.logs => tr('操作日志', 'Operation Logs'),
    HubDestination.settings => tr('设置与备份', 'Settings'),
  };

  IconData get icon => switch (this) {
    HubDestination.sync => Icons.sync_outlined,
    HubDestination.changes => Icons.difference_outlined,
    HubDestination.mcp => Icons.dns_outlined,
    HubDestination.logs => Icons.receipt_long_outlined,
    HubDestination.settings => Icons.tune_outlined,
  };

  IconData get activeIcon => switch (this) {
    HubDestination.sync => Icons.sync,
    HubDestination.changes => Icons.difference,
    HubDestination.mcp => Icons.dns,
    HubDestination.logs => Icons.receipt_long,
    HubDestination.settings => Icons.tune,
  };
}

/// 桌面端左侧常驻导航栏（窄窗口自动切换为 64px 紧凑图标栏）。
class AppSidebar extends StatelessWidget {
  const AppSidebar({
    super.key,
    required this.selected,
    required this.onSelect,
    required this.compact,
    required this.serverCount,
    required this.logFailureCount,
    required this.webDavReady,
    required this.onOpenWebDavSettings,
    this.pendingChangeCount = 0,
    this.operationLogs,
  });

  final HubDestination selected;
  final ValueChanged<HubDestination> onSelect;
  final bool compact;
  final int serverCount;
  final int logFailureCount;
  final bool webDavReady;
  final VoidCallback onOpenWebDavSettings;
  final int pendingChangeCount;
  final OperationLogStore? operationLogs;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final semantic = AppSemanticColors.of(context);
    final themePref = AppThemeMode.current;

    return Container(
      width: compact ? 64 : 248,
      color: semantic.sidebarBg,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: EdgeInsets.fromLTRB(
              compact ? 12 : 16,
              compact ? 12 : 16,
              compact ? 12 : 16,
              compact ? 10 : 12,
            ),
            child: compact
                ? Center(child: _BrandMark(scheme: scheme))
                : Row(
                    children: [
                      _BrandMark(scheme: scheme),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              AppBrand.displayName,
                              style: theme.textTheme.titleSmall,
                              overflow: TextOverflow.ellipsis,
                            ),
                            Text(
                              tr('配置工作台', 'Agent Workbench'),
                              style: theme.textTheme.labelSmall,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
          ),
          const Divider(),
          Expanded(
            child: LayoutBuilder(
              builder: (context, constraints) {
                final showLogsPanel =
                    !compact &&
                    operationLogs != null &&
                    constraints.maxHeight >= 300;
                final navItems = <Widget>[
                  for (final dest in HubDestination.values)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 4),
                      child: _SidebarNavItem(
                        destination: dest,
                        selected: dest == selected,
                        compact: compact,
                        badgeText: switch (dest) {
                          HubDestination.changes when pendingChangeCount > 0 =>
                            '$pendingChangeCount',
                          HubDestination.mcp => '$serverCount',
                          HubDestination.logs when logFailureCount > 0 =>
                            '$logFailureCount',
                          _ => null,
                        },
                        badgeAlert:
                            dest == HubDestination.logs && logFailureCount > 0,
                        onTap: () => onSelect(dest),
                      ),
                    ),
                ];

                if (showLogsPanel) {
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Padding(
                        padding: const EdgeInsets.fromLTRB(10, 10, 10, 8),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: navItems,
                        ),
                      ),
                      const Divider(),
                      Expanded(
                        child: ListenableBuilder(
                          listenable: operationLogs!,
                          builder: (context, _) => SidebarRecentLogsPanel(
                            entries: operationLogs!.entries,
                            totalCount: operationLogs!.length,
                            onOpenAll: () => onSelect(HubDestination.logs),
                          ),
                        ),
                      ),
                    ],
                  );
                }

                return ListView(
                  padding: EdgeInsets.symmetric(
                    horizontal: compact ? 8 : 10,
                    vertical: 10,
                  ),
                  children: navItems,
                );
              },
            ),
          ),
          if (compact && operationLogs != null)
            _CompactLatestLogIndicator(
              operationLogs: operationLogs!,
              onTap: () => onSelect(HubDestination.logs),
            ),
          const Divider(),
          if (compact)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 8),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  _CompactWebDavButton(
                    webDavReady: webDavReady,
                    onTap: onOpenWebDavSettings,
                  ),
                  const SizedBox(height: 4),
                  _CompactLocaleButton(
                    onTap: () {
                      final next = AppLocale.isZh
                          ? AppLanguage.en
                          : AppLanguage.zh;
                      AppLocale.setLanguage(next);
                    },
                  ),
                  const SizedBox(height: 2),
                  IconButton(
                    tooltip: tr(
                      '主题：${themePref.label}（点击切换）',
                      'Theme: ${themePref.label}',
                    ),
                    constraints: const BoxConstraints.tightFor(
                      width: 36,
                      height: 32,
                    ),
                    padding: EdgeInsets.zero,
                    visualDensity: VisualDensity.compact,
                    onPressed: AppThemeMode.cycle,
                    icon: Icon(themePref.icon, size: 18),
                  ),
                  IconButton(
                    tooltip: tr('检查更新', 'Check for updates'),
                    constraints: const BoxConstraints.tightFor(
                      width: 36,
                      height: 32,
                    ),
                    padding: EdgeInsets.zero,
                    visualDensity: VisualDensity.compact,
                    onPressed: () =>
                        pushAppPage<void>(context, const AppUpdateScreen()),
                    icon: const Icon(Icons.upgrade, size: 18),
                  ),
                ],
              ),
            )
          else
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 10, 12, 12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  InkWell(
                    borderRadius: BorderRadius.circular(AppRadius.md),
                    onTap: onOpenWebDavSettings,
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 7,
                      ),
                      decoration: BoxDecoration(
                        color: semantic.subtleBg,
                        borderRadius: BorderRadius.circular(AppRadius.md),
                        border: Border.all(color: semantic.hairline),
                      ),
                      child: Row(
                        children: [
                          Container(
                            width: 7,
                            height: 7,
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              color: webDavReady
                                  ? semantic.success
                                  : scheme.onSurfaceVariant.withValues(
                                      alpha: 0.45,
                                    ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              webDavReady
                                  ? tr('WebDAV 已配置', 'WebDAV Ready')
                                  : tr('WebDAV 未启用', 'WebDAV Off'),
                              style: theme.textTheme.labelSmall,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                          Icon(
                            Icons.chevron_right,
                            size: 14,
                            color: scheme.onSurfaceVariant,
                          ),
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(height: 8),
                  Row(
                    children: [
                      IconButton(
                        tooltip: tr(
                          '主题：${themePref.label}（点击切换）',
                          'Theme: ${themePref.label}',
                        ),
                        visualDensity: VisualDensity.compact,
                        onPressed: AppThemeMode.cycle,
                        icon: Icon(themePref.icon, size: 18),
                      ),
                      const SizedBox(width: 4),
                      InkWell(
                        borderRadius: BorderRadius.circular(AppRadius.sm),
                        onTap: () {
                          final next = AppLocale.isZh
                              ? AppLanguage.en
                              : AppLanguage.zh;
                          AppLocale.setLanguage(next);
                        },
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 4,
                          ),
                          decoration: BoxDecoration(
                            borderRadius: BorderRadius.circular(AppRadius.sm),
                            border: Border.all(color: semantic.hairline),
                          ),
                          child: Text(
                            AppLocale.isZh ? '中文' : 'EN',
                            style: theme.textTheme.labelSmall,
                          ),
                        ),
                      ),
                      const Spacer(),
                      IconButton(
                        tooltip: tr('检查更新', 'Check for updates'),
                        visualDensity: VisualDensity.compact,
                        onPressed: () =>
                            pushAppPage<void>(context, const AppUpdateScreen()),
                        icon: const Icon(Icons.upgrade, size: 18),
                      ),
                    ],
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

class _BrandMark extends StatelessWidget {
  const _BrandMark({required this.scheme});

  final ColorScheme scheme;

  @override
  Widget build(BuildContext context) {
    return SizedBox.square(
      dimension: 28,
      child: Image.asset(
        'assets/app_icon_256.png',
        width: 28,
        height: 28,
        fit: BoxFit.contain,
        filterQuality: FilterQuality.medium,
        errorBuilder: (context, error, stackTrace) => Container(
          width: 28,
          height: 28,
          decoration: BoxDecoration(
            color: scheme.primaryContainer,
            borderRadius: BorderRadius.circular(AppRadius.md),
            border: Border.all(color: scheme.primary.withValues(alpha: 0.3)),
          ),
          child: Icon(Icons.hub_outlined, size: 16, color: scheme.primary),
        ),
      ),
    );
  }
}

class _CompactWebDavButton extends StatelessWidget {
  const _CompactWebDavButton({
    required this.webDavReady,
    required this.onTap,
  });

  final bool webDavReady;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final semantic = AppSemanticColors.of(context);
    final label = webDavReady
        ? tr('WebDAV 已配置', 'WebDAV Ready')
        : tr('WebDAV 未启用', 'WebDAV Off');
    final dotColor = webDavReady
        ? semantic.success
        : scheme.onSurfaceVariant.withValues(alpha: 0.55);

    return Tooltip(
      message: label,
      child: InkWell(
        borderRadius: BorderRadius.circular(AppRadius.md),
        onTap: onTap,
        child: Container(
          width: 40,
          height: 28,
          decoration: BoxDecoration(
            color: semantic.subtleBg,
            borderRadius: BorderRadius.circular(AppRadius.md),
            border: Border.all(color: semantic.hairline),
          ),
          child: Stack(
            alignment: Alignment.center,
            children: [
              Icon(
                webDavReady
                    ? Icons.cloud_done_outlined
                    : Icons.cloud_off_outlined,
                size: 16,
                color: webDavReady ? semantic.success : scheme.onSurfaceVariant,
              ),
              Positioned(
                right: 5,
                top: 5,
                child: Container(
                  width: 6,
                  height: 6,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: dotColor,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _CompactLocaleButton extends StatelessWidget {
  const _CompactLocaleButton({required this.onTap});

  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final semantic = AppSemanticColors.of(context);
    return Tooltip(
      message: tr('切换语言（当前：中文）', 'Switch language (Current: EN)'),
      child: InkWell(
        borderRadius: BorderRadius.circular(AppRadius.sm),
        onTap: onTap,
        child: Container(
          width: 40,
          height: 24,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(AppRadius.sm),
            border: Border.all(color: semantic.hairline),
          ),
          child: Text(
            AppLocale.isZh ? '中文' : 'EN',
            style: theme.textTheme.labelSmall,
          ),
        ),
      ),
    );
  }
}

class _SidebarNavItem extends StatelessWidget {
  const _SidebarNavItem({
    required this.destination,
    required this.selected,
    required this.compact,
    required this.onTap,
    this.badgeText,
    this.badgeAlert = false,
  });

  final HubDestination destination;
  final bool selected;
  final bool compact;
  final VoidCallback onTap;
  final String? badgeText;
  final bool badgeAlert;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final semantic = AppSemanticColors.of(context);
    final fg = selected ? scheme.onPrimaryContainer : scheme.onSurfaceVariant;
    final bg = selected ? scheme.primaryContainer : scheme.surface.withValues(alpha: 0);
    final badgeStyle = AppTypography.tabularFigures(
      (theme.textTheme.labelSmall ?? const TextStyle(fontSize: 11)).copyWith(
        color: badgeAlert ? scheme.onErrorContainer : scheme.onSurfaceVariant,
      ),
    );

    final item = Material(
      color: bg,
      borderRadius: BorderRadius.circular(AppRadius.md),
      child: InkWell(
        borderRadius: BorderRadius.circular(AppRadius.md),
        onTap: onTap,
        child: Container(
          height: 38,
          padding: EdgeInsets.symmetric(horizontal: compact ? 0 : 10),
          alignment: Alignment.center,
          child: compact
              ? SizedBox(
                  width: 48,
                  height: 38,
                  child: Stack(
                    alignment: Alignment.center,
                    children: [
                      Icon(
                        selected ? destination.activeIcon : destination.icon,
                        size: 19,
                        color: selected ? scheme.primary : fg,
                      ),
                      if (badgeText != null)
                        Positioned(
                          right: 2,
                          top: 2,
                          child: Container(
                            constraints: const BoxConstraints(
                              minWidth: 16,
                              maxWidth: 32,
                            ),
                            padding: const EdgeInsets.symmetric(horizontal: 4),
                            decoration: BoxDecoration(
                              color: badgeAlert
                                  ? scheme.errorContainer
                                  : semantic.subtleBg,
                              borderRadius: BorderRadius.circular(999),
                              border: Border.all(
                                color: badgeAlert
                                    ? scheme.error.withValues(alpha: 0.4)
                                    : semantic.hairline,
                              ),
                            ),
                            child: Text(
                              badgeText!,
                              textAlign: TextAlign.center,
                              overflow: TextOverflow.ellipsis,
                              style: badgeStyle.copyWith(height: 1.2),
                            ),
                          ),
                        ),
                    ],
                  ),
                )
              : Row(
                  children: [
                    Icon(
                      selected ? destination.activeIcon : destination.icon,
                      size: 18,
                      color: selected ? scheme.primary : fg,
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        destination.label,
                        style: theme.textTheme.labelLarge?.copyWith(
                          color: selected ? scheme.onSurface : fg,
                          fontWeight: selected
                              ? FontWeight.w600
                              : FontWeight.w500,
                        ),
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    if (badgeText != null)
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 1.5,
                        ),
                        decoration: BoxDecoration(
                          color: badgeAlert
                              ? scheme.errorContainer
                              : semantic.subtleBg,
                          borderRadius: BorderRadius.circular(999),
                        ),
                        child: Text(
                          badgeText!,
                          style: badgeStyle,
                        ),
                      ),
                  ],
                ),
        ),
      ),
    );

    final tooltipMessage = badgeText != null
        ? '${destination.label} ($badgeText)'
        : destination.label;
    return compact ? Tooltip(message: tooltipMessage, child: item) : item;
  }
}

class _CompactLatestLogIndicator extends StatelessWidget {
  const _CompactLatestLogIndicator({
    required this.operationLogs,
    required this.onTap,
  });

  final OperationLogStore operationLogs;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final semantic = AppSemanticColors.of(context);
    return ListenableBuilder(
      listenable: operationLogs,
      builder: (context, _) {
        final latest = operationLogs.latest;
        final color = latest == null
            ? scheme.onSurfaceVariant.withValues(alpha: 0.45)
            : switch (latest.status) {
                OperationLogStatus.success => semantic.success,
                OperationLogStatus.partial => semantic.warning,
                OperationLogStatus.failure => scheme.error,
              };
        final tooltip = latest == null
            ? tr('暂无操作日志', 'No operation logs yet')
            : '${latest.status.label} · ${latest.action}\n${latest.summary}';
        return Padding(
          padding: const EdgeInsets.only(bottom: 4),
          child: Center(
            child: Tooltip(
              message: tooltip,
              child: IconButton(
                constraints: const BoxConstraints.tightFor(
                  width: 36,
                  height: 30,
                ),
                padding: EdgeInsets.zero,
                onPressed: onTap,
                icon: Container(
                  width: 10,
                  height: 10,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: color,
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

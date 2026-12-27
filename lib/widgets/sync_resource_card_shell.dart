import 'package:flutter/material.dart';

import '../common/app_theme.dart';

/// 同步中心与资源卡片统一外壳：圆角描边、图标徽标、标题与状态徽章、操作区与可折叠详情区。
class SyncResourceCardShell extends StatelessWidget {
  const SyncResourceCardShell({
    super.key,
    required this.icon,
    required this.title,
    this.subtitle,
    this.badges = const [],
    this.description,
    this.beforeActions = const [],
    this.actions,
    this.secondaryStrip,
    this.afterActions = const [],
    this.statusBar,
    this.footer,
    this.showFooterDivider = true,
    this.padding = const EdgeInsets.fromLTRB(16, 14, 16, 10),
  });

  final IconData icon;
  final String title;
  final Widget? subtitle;
  final List<Widget> badges;
  final Widget? description;
  final List<Widget> beforeActions;
  final Widget? actions;
  final Widget? secondaryStrip;
  final List<Widget> afterActions;
  final Widget? statusBar;
  final Widget? footer;
  final bool showFooterDivider;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;

    return Card(
      clipBehavior: Clip.antiAlias,
      child: Padding(
        padding: padding,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Container(
                  width: 34,
                  height: 34,
                  decoration: BoxDecoration(
                    color: scheme.primaryContainer,
                    borderRadius: BorderRadius.circular(AppRadius.md),
                    border: Border.all(
                      color: scheme.primary.withValues(alpha: 0.25),
                    ),
                  ),
                  child: Icon(icon, size: 18, color: scheme.primary),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              title,
                              style: theme.textTheme.titleMedium,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                          for (final badge in badges) ...[
                            const SizedBox(width: 6),
                            badge,
                          ],
                        ],
                      ),
                      if (subtitle != null) ...[
                        const SizedBox(height: 2),
                        subtitle!,
                      ],
                    ],
                  ),
                ),
              ],
            ),
            if (description != null) ...[
              const SizedBox(height: 8),
              description!,
            ],
            for (final child in beforeActions) ...[
              const SizedBox(height: 8),
              child,
            ],
            if (actions != null) ...[
              const SizedBox(height: 12),
              actions!,
            ],
            if (secondaryStrip != null) ...[
              const SizedBox(height: 8),
              secondaryStrip!,
            ],
            for (final child in afterActions) ...[
              const SizedBox(height: 8),
              child,
            ],
            ?statusBar,
            if (footer != null) ...[
              if (showFooterDivider) ...[
                const SizedBox(height: 8),
                const Divider(),
              ] else
                const SizedBox(height: 6),
              footer!,
            ],
          ],
        ),
      ),
    );
  }
}

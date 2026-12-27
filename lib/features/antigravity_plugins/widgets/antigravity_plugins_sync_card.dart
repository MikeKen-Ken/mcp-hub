import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../../common/app_locale.dart';
import '../../../common/app_theme.dart';
import '../../../common/package_time.dart';
import '../../../controllers/hub_controller.dart';
import '../../../services/mcp_paths.dart';
import '../../../webdav/webdav_sync_service.dart';
import '../../../widgets/empty_state_view.dart';
import '../../../widgets/hub_notice/hub_notice.dart';
import '../../../widgets/op_status/op_status.dart';
import '../../../widgets/sync_confirm/sync_confirm.dart';
import '../../../widgets/sync_resource_card_shell.dart';
import '../../change_diff/change_diff.dart';
import '../../hub_configuration/hub_configuration.dart';
import '../../hub_configuration/widgets/directory_path_row.dart';
import '../../hub_configuration/widgets/sync_status_pill.dart';
import '../../skill_sync/skill_sync.dart';
import '../../sync_status/sync_status.dart';
import '../antigravity_plugin_sync_service.dart';

class AntigravityPluginsSyncCard extends StatelessWidget {
  const AntigravityPluginsSyncCard({super.key, this.onInspectChanges});

  final ValueChanged<DiffCompareMode>? onInspectChanges;

  Future<void> _run(
    BuildContext context,
    Future<SkillSyncResult> Function() action,
  ) async {
    final result = await action();
    if (!context.mounted) return;
    showHubNotice(context, message: result.message, ok: result.ok);
  }

  Future<void> _applyWithConfirmation(
    BuildContext context,
    HubController hub,
    AntigravityPluginSyncService pluginSync,
  ) async {
    final extraPluginsToDelete = await pluginSync.previewExtraPluginsToDelete();
    if (!context.mounted) return;
    if (extraPluginsToDelete.isNotEmpty) {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (dialogCtx) {
          final dialogTheme = Theme.of(dialogCtx);
          return AlertDialog(
            title: Text(
              tr(
                '确认删除本地多余插件？',
                'Confirm removing extra local plugins?',
              ),
            ),
            content: SizedBox(
              width: 520,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    tr(
                      '应用缓存将从磁盘永久删除以下 ${extraPluginsToDelete.length} 个未包含在缓存中的本地插件目录：',
                      'Applying cache will permanently delete the following ${extraPluginsToDelete.length} local plugin directory(s) missing from cache:',
                    ),
                  ),
                  const SizedBox(height: 10),
                  ConstrainedBox(
                    constraints: const BoxConstraints(maxHeight: 220),
                    child: SingleChildScrollView(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          for (final item in extraPluginsToDelete)
                            Padding(
                              padding: const EdgeInsets.only(bottom: 6),
                              child: SelectableText(
                                '• ${item.title} (${item.dirName})\n  ${item.path}',
                                style: AppTypography.monoOf(
                                  dialogCtx,
                                  fontSize: 12,
                                  color: dialogTheme.colorScheme.onSurfaceVariant,
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(dialogCtx).pop(false),
                child: Text(tr('取消', 'Cancel')),
              ),
              FilledButton(
                style: AppTheme.destructiveButtonStyle(dialogCtx),
                onPressed: () => Navigator.of(dialogCtx).pop(true),
                child: Text(tr('确认删除并应用', 'Delete & Apply')),
              ),
            ],
          );
        },
      );
      if (confirmed != true || !context.mounted) return;
    }
    await _run(context, hub.applyAntigravityPluginsFromCache);
  }

  @override
  Widget build(BuildContext context) {
    final hub = context.read<HubController>();
    final pluginSync = context
        .select<HubController, AntigravityPluginSyncService>(
          (h) => h.antigravityPlugins,
        );
    final hubConfig = context.select<HubController, HubConfigurationSession>(
      (h) => h.hubConfiguration,
    );
    final webDavSync = context.select<HubController, WebDavSyncService>(
      (h) => h.webDavSync,
    );
    final skillSync = context.select<HubController, SkillSyncService>(
      (h) => h.skillSync,
    );
    final syncAttempts = context.select<HubController, LastSyncAttemptStore>(
      (h) => h.syncAttempts,
    );
    final supported = context.select<HubController, bool>(
      (h) => h.isDesktopSupported,
    );
    final webDavReady = context.select<HubController, bool>(
      (h) => h.isWebDavReady,
    );
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final semantic = AppSemanticColors.of(context);
    final cloudStyle = OutlinedButton.styleFrom(
      minimumSize: const Size(0, 30),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
    );

    return ListenableBuilder(
      listenable: Listenable.merge([
        pluginSync,
        hubConfig,
        webDavSync,
        skillSync,
        syncAttempts,
      ]),
      builder: (context, _) {
        final busy = hub.isSyncBusy;
        final thisBusy = pluginSync.status == SkillSyncStatus.syncing;
        final selectedCount = pluginSync.selectedDirNames.length;
        final cachedCount = pluginSync.cachedPluginNames.length;
        final canPush = selectedCount > 0 || pluginSync.hasLocalConfig;
        final canApply = cachedCount > 0 || pluginSync.hasCachedConfig;

        return SyncResourceCardShell(
          icon: Icons.extension_outlined,
          title: tr(
            'Antigravity 插件（跨电脑同步）',
            'Antigravity Plugins (Cross-PC Sync)',
          ),
          badges: [
            SyncStatusPill(
              icon: Icons.check_circle_outline,
              label: tr(
                '已选 $selectedCount / 共 ${pluginSync.plugins.length}',
                '$selectedCount/${pluginSync.plugins.length} selected',
              ),
              active: selectedCount > 0,
            ),
            SyncStatusPill(
              icon: Icons.inventory_2_outlined,
              label: tr('缓存 $cachedCount', 'Cached $cachedCount'),
              active: cachedCount > 0,
            ),
          ],
          subtitle: SyncAttemptStatus(
            attempt: hub.syncAttempts.get(
              LastSyncAttemptKeys.antigravityPlugins,
            ),
            versionLabel: supported && webDavReady
                ? currentPackageVersionLabel(pluginSync.uploadedAt)
                : null,
            syncing: thisBusy,
            unavailableLabel: !supported
                ? tr(
                    '当前平台不支持插件同步',
                    'Plugin sync is not supported on this platform',
                  )
                : (webDavReady
                      ? null
                      : tr(
                          'WebDAV 尚未就绪，仍可应用本地缓存',
                          'WebDAV is not ready; local cache can still be applied',
                        )),
          ),
          description: Text(
            tr(
              '按字节增量 Diff 直接写入插件及配置（config.json、sidecars、plugin_data），并清理缓存中不存在的本地多余插件（保留已有插件内 node_modules/.data 与本机凭据）：无变动自动跳过，仅在遇到真实文件占用或写入失败时暂缓并展示原因。',
              'Byte-level incremental diff writes plugins & config directly and removes extra local plugins missing from cache (preserving node_modules/.data inside kept plugins and local credentials): skips unchanged files and only defers with exact diagnostics on file lock or write error.',
            ),
            style: theme.textTheme.bodySmall,
          ),
          beforeActions: [
            if (pluginSync.plugins.isEmpty)
              EmptyStateView(
                compact: true,
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 10,
                ),
                icon: Icons.extension_off_outlined,
                title: tr(
                  '当前未发现 ~/.gemini/config/plugins 下的插件（下载并应用后会自动出现在此处）。',
                  'No local plugins found under ~/.gemini/config/plugins.',
                ),
              )
            else
              Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      Text(
                        tr(
                          '已选 ${pluginSync.selectedDirNames.length} / ${pluginSync.plugins.length}',
                          '${pluginSync.selectedDirNames.length} / ${pluginSync.plugins.length} selected',
                        ),
                        style: AppTypography.tabularFigures(
                          theme.textTheme.labelSmall!,
                        ),
                      ),
                      const Spacer(),
                      TextButton(
                        onPressed: busy
                            ? null
                            : () async {
                                final allSelected =
                                    pluginSync.selectedDirNames.length ==
                                    pluginSync.plugins.length;
                                await pluginSync.setAllPluginsSelected(
                                  !allSelected,
                                );
                              },
                        child: Text(
                          pluginSync.selectedDirNames.length ==
                                  pluginSync.plugins.length
                              ? tr('取消全选', 'Deselect all')
                              : tr('全选', 'Select all'),
                        ),
                      ),
                    ],
                  ),
                  Material(
                    color: scheme.surfaceContainerLowest,
                    clipBehavior: Clip.antiAlias,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(AppRadius.md),
                      side: BorderSide(color: semantic.hairline),
                    ),
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxHeight: 190),
                      child: ListView.separated(
                        shrinkWrap: true,
                        itemCount: pluginSync.plugins.length,
                        separatorBuilder: (_, _) =>
                            Divider(height: 1, color: semantic.hairline),
                        itemBuilder: (_, index) {
                          final plugin = pluginSync.plugins[index];
                          final checked = pluginSync.isSelected(plugin);
                          return CheckboxListTile(
                            dense: true,
                            visualDensity: VisualDensity.compact,
                            value: checked,
                            onChanged: busy
                                ? null
                                : (val) => pluginSync.setPluginSelected(
                                    plugin.dirName,
                                    val ?? false,
                                  ),
                            title: Row(
                              children: [
                                Flexible(
                                  child: Text(
                                    plugin.title,
                                    overflow: TextOverflow.ellipsis,
                                    style: theme.textTheme.bodyMedium?.copyWith(
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 6),
                                _KindBadge(
                                  isMarketplace:
                                      plugin.isExternalOrMarketplace,
                                  hasPackageJson: plugin.hasPackageJson,
                                ),
                              ],
                            ),
                            subtitle: Text(
                              plugin.dirName +
                                  (plugin.version.isNotEmpty
                                      ? ' · v${plugin.version}'
                                      : ''),
                              style: theme.textTheme.labelSmall,
                            ),
                          );
                        },
                      ),
                    ),
                  ),
                ],
              ),
          ],
          actions: Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              OutlinedButton.icon(
                style: cloudStyle,
                onPressed: !supported || !webDavReady || busy
                    ? null
                    : () async {
                        final ok = await confirmRemoteDownload(
                          context,
                          title: tr(
                            '确认下载 Antigravity 插件？',
                            'Download Antigravity plugins?',
                          ),
                          body: tr(
                            '这会从 WebDAV 下载远端 Antigravity 插件与配置压缩包并覆盖本地缓存目录（尚未应用到 Antigravity 正式插件目录）。',
                            'This downloads the remote Antigravity plugins & config archive and replaces the local cache without touching installed plugins yet.',
                          ),
                          packages: [
                            RemotePackageDateQuery(
                              label: tr(
                                'Antigravity 插件',
                                'Antigravity Plugins',
                              ),
                              load: pluginSync.peekRemoteUploadedAt,
                            ),
                          ],
                        );
                        if (!ok || !context.mounted) return;
                        await _run(
                          context,
                          hub.pullAntigravityPluginsFromWebDav,
                        );
                      },
                icon: const Icon(Icons.cloud_download_outlined, size: 15),
                label: Text(tr('下载', 'Download')),
              ),
              OutlinedButton.icon(
                style: cloudStyle,
                onPressed: !supported || !webDavReady || busy
                    ? null
                    : () async {
                        final ok = await confirmLiveCatalogMerge(
                          context,
                          title: tr(
                            '确认合并 Antigravity 插件？',
                            'Merge Antigravity plugins?',
                          ),
                          body: tr(
                            '这会保留本地已勾选的插件与配置，并与远端插件包合并写入本地缓存（尚未覆盖正式目录）。',
                            'This merges remote plugins & config with your locally selected plugins into the local cache.',
                          ),
                        );
                        if (!ok || !context.mounted) return;
                        await _run(
                          context,
                          hub.mergeAntigravityPluginsFromWebDav,
                        );
                      },
                icon: const Icon(Icons.merge_outlined, size: 15),
                label: Text(tr('合并', 'Merge')),
              ),
              OutlinedButton.icon(
                style: cloudStyle,
                onPressed: !supported || !webDavReady || busy || !canPush
                    ? null
                    : () async {
                        final ok = await confirmRemoteOverwrite(
                          context,
                          scope: tr(
                            'Antigravity 插件（$selectedCount 个）与配置',
                            'Antigravity plugins ($selectedCount) & config',
                          ),
                          onInspectChanges: onInspectChanges == null
                              ? null
                              : () => onInspectChanges!(
                                  DiffCompareMode.uncommitted,
                                ),
                          loadWarningBanner: () async {
                            final remoteMod = await pluginSync
                                .peekRemoteUploadedAt();
                            final localMod = pluginSync.uploadedAt;
                            if (remoteMod != null &&
                                (localMod == null ||
                                    remoteMod.isAfter(localMod))) {
                              return tr(
                                '远端插件包似乎比本机记录更新（${formatPackageTime(remoteMod)}），建议先「合并」再上传。',
                                'Remote archive appears newer (${formatPackageTime(remoteMod)}). Consider merging first.',
                              );
                            }
                            return null;
                          },
                        );
                        if (!ok || !context.mounted) return;
                        await _run(
                          context,
                          hub.pushAntigravityPluginsToWebDav,
                        );
                      },
                icon: const Icon(Icons.cloud_upload_outlined, size: 15),
                label: Text(tr('上传', 'Upload')),
              ),
              FilledButton.tonalIcon(
                style: FilledButton.styleFrom(
                  minimumSize: const Size(0, 30),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 4,
                  ),
                ),
                onPressed: !supported || busy || !canApply
                    ? null
                    : () => _applyWithConfirmation(context, hub, pluginSync),
                icon: const Icon(Icons.install_desktop_outlined, size: 15),
                label: Text(tr('应用到 Antigravity', 'Apply to Antigravity')),
              ),
            ],
          ),
          afterActions: [
            if (pluginSync.hasPendingColdApply)
              Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: semantic.warningContainer,
                  borderRadius: BorderRadius.circular(AppRadius.md),
                  border: Border.all(
                    color: semantic.warning.withValues(alpha: 0.45),
                  ),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Icon(
                          Icons.pending_actions_outlined,
                          size: 16,
                          color: semantic.onWarningContainer,
                        ),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            pluginSync.lastFailureReasons.isNotEmpty
                                ? tr(
                                    '以下 ${pluginSync.pendingColdItems.length} 项写入失败并已暂缓（关闭 Antigravity 后将自动重试）',
                                    '${pluginSync.pendingColdItems.length} item(s) failed to write and were deferred (auto-retries on exit)',
                                  )
                                : tr(
                                    '检测到 Antigravity 正在运行：以下 ${pluginSync.pendingColdItems.length} 项已暂缓应用（关闭 Antigravity 后将自动应用）',
                                    'Antigravity is running: ${pluginSync.pendingColdItems.length} item(s) deferred (auto-applies once closed)',
                                  ),
                            style: theme.textTheme.bodySmall?.copyWith(
                              fontWeight: FontWeight.w600,
                              color: semantic.onWarningContainer,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 6),
                    for (final item in pluginSync.pendingColdItems)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 2),
                        child: Text(
                          '• ${item.label} — ${item.reason}',
                          style: theme.textTheme.labelSmall?.copyWith(
                            color: semantic.onWarningContainer,
                          ),
                        ),
                      ),
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      children: [
                        FilledButton.tonalIcon(
                          style: FilledButton.styleFrom(
                            minimumSize: const Size(0, 28),
                            padding: const EdgeInsets.symmetric(
                              horizontal: 10,
                              vertical: 4,
                            ),
                          ),
                          onPressed: !supported || busy
                              ? null
                              : () => _run(
                                  context,
                                  hub.restartAntigravityAndApplyPlugins,
                                ),
                          icon: const Icon(Icons.restart_alt, size: 15),
                          label: Text(
                            tr(
                              '平滑重启 Antigravity 并应用',
                              'Restart Antigravity & Apply',
                            ),
                          ),
                        ),
                        OutlinedButton.icon(
                          style: cloudStyle,
                          onPressed: !supported || busy
                              ? null
                              : () => _applyWithConfirmation(
                                  context,
                                  hub,
                                  pluginSync,
                                ),
                          icon: const Icon(Icons.refresh, size: 15),
                          label: Text(tr('重试应用', 'Retry Apply')),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            if (!thisBusy && pluginSync.lastFailureReasons.isNotEmpty)
              Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: scheme.errorContainer.withValues(alpha: 0.45),
                  borderRadius: BorderRadius.circular(AppRadius.md),
                  border: Border.all(
                    color: scheme.error.withValues(alpha: 0.5),
                  ),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      tr(
                        '写入失败明细（可复制排查）：',
                        'Write failure diagnostics (selectable):',
                      ),
                      style: theme.textTheme.labelMedium?.copyWith(
                        fontWeight: FontWeight.w600,
                        color: scheme.onErrorContainer,
                      ),
                    ),
                    const SizedBox(height: 4),
                    SelectableText(
                      pluginSync.lastFailureReasons
                          .map((e) => '• $e')
                          .join('\n'),
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: scheme.onErrorContainer,
                      ),
                    ),
                  ],
                ),
              ),
          ],
          statusBar: OpStatusBar(
            progress: thisBusy ? pluginSync.progress : null,
            errorMessage: thisBusy ? null : pluginSync.lastError,
          ),
          showFooterDivider: false,
          footer: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              DirectoryPathRow(
                label: tr('插件目录', 'Plugins dir'),
                displayPath: McpPaths.antigravityPluginsPath,
                directoryPath: McpPaths.antigravityPluginsPath,
                enabled: supported,
              ),
              DirectoryPathRow(
                label: tr('配置与数据', 'Config & data'),
                displayPath:
                    '${McpPaths.antigravityConfigJsonPath}  +  ${McpPaths.antigravityPluginDataPath}',
                directoryPath: McpPaths.antigravityPluginDataPath,
                enabled: supported,
              ),
              DirectoryPathRow(
                label: tr('插件缓存', 'Plugin cache'),
                displayPath: McpPaths.antigravityPluginsCachePath,
                directoryPath: McpPaths.antigravityPluginsCachePath,
                enabled: supported,
              ),
            ],
          ),
        );
      },
    );
  }
}

class _KindBadge extends StatelessWidget {
  const _KindBadge({
    required this.isMarketplace,
    required this.hasPackageJson,
  });

  final bool isMarketplace;
  final bool hasPackageJson;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final semantic = AppSemanticColors.of(context);
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
          decoration: BoxDecoration(
            color: isMarketplace
                ? semantic.subtleBg
                : scheme.primaryContainer,
            borderRadius: BorderRadius.circular(AppRadius.xs),
            border: isMarketplace
                ? Border.all(color: semantic.hairline)
                : null,
          ),
          child: Text(
            isMarketplace ? tr('市场/外部', 'External') : tr('自研', 'Custom'),
            style: theme.textTheme.labelSmall?.copyWith(
              fontSize: 11,
              fontWeight: FontWeight.w600,
              color: isMarketplace
                  ? scheme.onSurfaceVariant
                  : scheme.onPrimaryContainer,
            ),
          ),
        ),
        if (hasPackageJson) ...[
          const SizedBox(width: 4),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
            decoration: BoxDecoration(
              color: scheme.secondaryContainer.withValues(alpha: 0.8),
              borderRadius: BorderRadius.circular(AppRadius.xs),
            ),
            child: Text(
              'npm',
              style: theme.textTheme.labelSmall?.copyWith(
                fontSize: 11,
                color: scheme.onSecondaryContainer,
              ),
            ),
          ),
        ],
      ],
    );
  }
}

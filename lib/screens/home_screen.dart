import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../common/app_locale.dart';
import '../common/app_motion.dart';
import '../common/package_time.dart';
import '../controllers/hub_controller.dart';
import '../features/antigravity_plugins/antigravity_plugins.dart';
import '../features/app_update/app_update_screen.dart';
import '../features/change_diff/change_diff.dart';
import '../features/hub_configuration/hub_configuration.dart';
import '../features/hub_configuration/widgets/hub_configuration_bulk_card.dart';
import '../features/hub_configuration/widgets/sync_hub_view.dart';
import '../features/local_mcp/mcp_workbench_view.dart';
import '../features/operation_logs/operation_logs.dart';
import '../features/skill_sync/skill_sync.dart';
import '../features/sync_status/sync_status.dart';
import '../models/mcp_transport.dart';
import '../webdav/webdav_sync_service.dart';
import '../widgets/app_sidebar.dart';
import '../widgets/command_palette_dialog.dart';
import '../widgets/hub_notice/hub_notice.dart';
import '../widgets/sync_confirm/sync_confirm.dart';
import 'settings_hub_view.dart';

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  HubDestination _selected = HubDestination.sync;
  final Set<HubDestination> _visited = {HubDestination.sync};
  DiffCompareMode _changesInitialMode = DiffCompareMode.uncommitted;
  int _settingsInitialTab = 0;
  int _settingsNavToken = 0;
  int _changesNavToken = 0;
  bool _popWarningOpen = false;
  bool _paletteOpen = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      unawaited(maybePromptAppUpdate(context));
    });
  }

  void _selectDestination(
    HubDestination dest, {
    int settingsTab = 0,
    DiffCompareMode? changesMode,
  }) {
    setState(() {
      _selected = dest;
      _visited.add(dest);
      if (dest == HubDestination.settings) {
        _settingsInitialTab = settingsTab;
        _settingsNavToken += 1;
      }
      if (dest == HubDestination.changes) {
        _changesInitialMode = changesMode ?? DiffCompareMode.uncommitted;
        _changesNavToken += 1;
      }
    });
  }

  Future<void> _openCommandPalette() async {
    if (_paletteOpen || !mounted) return;
    final hub = context.read<HubController>();
    final supported = hub.isDesktopSupported;
    final webDavReady = hub.isWebDavReady;
    final busy = hub.isSyncBusy;

    final items = <CommandPaletteItem>[
      CommandPaletteItem(
        id: 'tab.sync',
        title: tr('切换到：同步中心', 'Switch tab: Sync Hub'),
        subtitle: tr('云端同步与本机资源分发总览', 'Cloud sync and local distribution'),
        category: tr('导航', 'Navigation'),
        shortcutHint: 'Ctrl+1',
        icon: Icons.sync_outlined,
        keywords: 'sync hub tab',
        onExecute: () => _selectDestination(HubDestination.sync),
      ),
      CommandPaletteItem(
        id: 'tab.changes',
        title: tr('切换到：变更对比', 'Switch tab: Changes & Diff'),
        subtitle: tr('查看未提交改动、待应用预览与历史备份对比', 'Inspect uncommitted, pending apply, and backup diffs'),
        category: tr('导航', 'Navigation'),
        shortcutHint: 'Ctrl+2',
        icon: Icons.difference_outlined,
        keywords: 'diff changes compare tab',
        onExecute: () => _selectDestination(HubDestination.changes),
      ),
      CommandPaletteItem(
        id: 'tab.mcp',
        title: tr('切换到：MCP 服务', 'Switch tab: MCP Servers'),
        subtitle: tr('管理本地 MCP 启停、克隆与客户端对齐', 'Manage local MCP servers and client alignment'),
        category: tr('导航', 'Navigation'),
        shortcutHint: 'Ctrl+3',
        icon: Icons.dns_outlined,
        keywords: 'mcp servers clients tab',
        onExecute: () => _selectDestination(HubDestination.mcp),
      ),
      CommandPaletteItem(
        id: 'tab.logs',
        title: tr('切换到：操作日志', 'Switch tab: Operation Logs'),
        subtitle: tr('查看同步、应用与转换历史明细', 'View sync, apply, and conversion history'),
        category: tr('导航', 'Navigation'),
        shortcutHint: 'Ctrl+4',
        icon: Icons.receipt_long_outlined,
        keywords: 'logs history tab',
        onExecute: () => _selectDestination(HubDestination.logs),
      ),
      CommandPaletteItem(
        id: 'tab.settings',
        title: tr('切换到：设置与备份', 'Switch tab: Settings & Backup'),
        subtitle: tr('主题、语言、WebDAV 与本地配置备份', 'Theme, language, WebDAV, and config backup'),
        category: tr('导航', 'Navigation'),
        shortcutHint: 'Ctrl+5',
        icon: Icons.tune_outlined,
        keywords: 'settings backup theme language tab',
        onExecute: () => _selectDestination(HubDestination.settings),
      ),
      CommandPaletteItem(
        id: 'sync.download',
        title: tr('下载 Hub 配置', 'Download Hub configuration'),
        subtitle: tr('从 WebDAV 覆盖下载清单、资源与插件', 'Download catalog, resources, and plugins from WebDAV'),
        category: tr('同步', 'Sync'),
        icon: Icons.cloud_download_outlined,
        keywords: 'download webdav hub configuration',
        enabled: supported && webDavReady && !busy,
        onExecute: () => _runDownloadHub(hub),
      ),
      CommandPaletteItem(
        id: 'sync.merge',
        title: tr('合并 Hub 配置', 'Merge Hub configuration'),
        subtitle: tr('从 WebDAV 三路合并清单与文件夹资源', 'Three-way merge catalog and folder resources from WebDAV'),
        category: tr('同步', 'Sync'),
        icon: Icons.merge_outlined,
        keywords: 'merge webdav hub configuration',
        enabled: supported && webDavReady && !busy,
        onExecute: () => _runMergeHub(hub),
      ),
      CommandPaletteItem(
        id: 'sync.upload',
        title: tr('上传 Hub 配置', 'Upload Hub configuration'),
        subtitle: tr('将本地清单、资源与插件上传到 WebDAV', 'Upload local catalog, resources, and plugins to WebDAV'),
        category: tr('同步', 'Sync'),
        icon: Icons.cloud_upload_outlined,
        keywords: 'upload webdav hub configuration',
        enabled: supported && webDavReady && !busy,
        onExecute: () => _runUploadHub(hub),
      ),
      CommandPaletteItem(
        id: 'local.apply',
        title: tr('应用文件夹资源', 'Apply Folder resources'),
        subtitle: tr('将本地缓存应用到 ~/.gemini', 'Apply local cache to ~/.gemini'),
        category: tr('本机', 'Local'),
        icon: Icons.install_desktop_outlined,
        keywords: 'apply folder resources cache',
        enabled: supported && !busy,
        onExecute: () => _runApplyFolderResources(hub),
      ),
      CommandPaletteItem(
        id: 'local.convert',
        title: tr('转换文件夹资源', 'Convert Folder resources'),
        subtitle: tr('从 Antigravity 转换分发到 Cursor / Codex / OpenCode', 'Convert resources to Cursor / Codex / OpenCode'),
        category: tr('本机', 'Local'),
        icon: Icons.transform_outlined,
        keywords: 'convert folder resources cursor codex opencode',
        enabled: supported && !busy,
        onExecute: () => _runConvertFolderResources(hub),
      ),
      CommandPaletteItem(
        id: 'mcp.write_clients',
        title: tr('写入全部客户端', 'Write to Clients'),
        subtitle: tr('将已启用的 MCP 清单写入各客户端配置文件', 'Write enabled MCP catalog to client config files'),
        category: 'MCP',
        icon: Icons.flash_on_outlined,
        keywords: 'write to clients align mcp',
        enabled: supported,
        onExecute: () => _runWriteToClients(hub),
      ),
      CommandPaletteItem(
        id: 'settings.webdav',
        title: tr('打开 WebDAV 设置', 'Open WebDAV Settings'),
        subtitle: tr('配置 WebDAV 地址、账号密码与自动同步策略', 'Configure WebDAV endpoint, credentials, and auto-sync'),
        category: tr('设置', 'Settings'),
        icon: Icons.cloud_outlined,
        keywords: 'webdav settings sync',
        onExecute: () =>
            _selectDestination(HubDestination.settings, settingsTab: 1),
      ),
      CommandPaletteItem(
        id: 'settings.backup',
        title: tr('打开配置备份设置', 'Open Config Backup Settings'),
        subtitle: tr('导出、导入和自动备份管理', 'Export, import, and manage automatic backups'),
        category: tr('设置', 'Settings'),
        icon: Icons.folder_zip_outlined,
        keywords: 'backup export import settings',
        onExecute: () =>
            _selectDestination(HubDestination.settings, settingsTab: 2),
      ),
      CommandPaletteItem(
        id: 'settings.update',
        title: tr('打开应用更新设置', 'Open App Update Settings'),
        subtitle: tr('检查 GitHub Release 新版本并一键安装', 'Check GitHub Releases for newer builds'),
        category: tr('设置', 'Settings'),
        icon: Icons.upgrade,
        keywords: 'app update release check version',
        onExecute: () {
          if (!mounted) return;
          pushAppPage<void>(context, const AppUpdateScreen());
        },
      ),
      for (final server in hub.servers)
        CommandPaletteItem(
          id: 'mcp.server.${server.id}',
          title: '${server.name} (${server.id})',
          subtitle:
              'MCP · ${server.transport == McpTransport.http ? (server.url ?? 'HTTP') : (server.command ?? 'stdio')} · ${server.enabled ? tr('已启用', 'Enabled') : tr('已停用', 'Disabled')}',
          category: 'MCP',
          icon: server.builtIn ? Icons.hub_outlined : Icons.extension_outlined,
          keywords:
              'mcp server ${server.id} ${server.name} ${server.command ?? ''} ${server.url ?? ''}',
          onExecute: () {
            _selectDestination(HubDestination.mcp);
            if (mounted) {
              showHubNotice(
                context,
                message: tr(
                  '已跳转到 MCP 服务：${server.name}',
                  'Jumped to MCP server: ${server.name}',
                ),
                ok: true,
              );
            }
          },
        ),
    ];

    _paletteOpen = true;
    try {
      await CommandPaletteDialog.show(context, items: items);
    } finally {
      _paletteOpen = false;
    }
  }

  Future<void> _runDownloadHub(HubController hub) async {
    if (!mounted) return;
    final confirmed = await confirmHubConfigurationDownload(
      context,
      loadCatalogUploadedAt: hub.peekRemoteCatalogUploadedAt,
      folderPackages: [
        for (final resource in AgentResourceKind.values)
          RemotePackageDateQuery(
            label: resource.label,
            load: () => hub.peekRemoteResourceUploadedAt(resource),
          ),
        RemotePackageDateQuery(
          label: tr('Antigravity 插件与配置', 'Antigravity Plugins & Config'),
          load: hub.antigravityPlugins.peekRemoteUploadedAt,
        ),
      ],
    );
    if (!confirmed || !mounted) return;
    final result = await hub.hubConfiguration.download();
    if (!mounted) return;
    showHubNotice(context, message: result.message, ok: result.ok);
  }

  Future<void> _runMergeHub(HubController hub) async {
    if (!mounted) return;
    final confirmed = await confirmHubConfigurationMerge(context);
    if (!confirmed || !mounted) return;
    final result = await hub.hubConfiguration.merge();
    if (!mounted) return;
    showHubNotice(context, message: result.message, ok: result.ok);
  }

  Future<void> _runUploadHub(HubController hub) async {
    if (!mounted) return;
    final confirmed = await confirmRemoteOverwrite(
      context,
      scope: tr(
        'Hub 配置、服务开关和路径、客户端资源、Antigravity 和 Codex 插件。环境变量只传名称。命令参数、URL 和文件内容会原样上传，请先确认没有写入密钥。',
        'Hub settings, service flags and paths, client files, Antigravity and Codex plugins. Only environment names are sent. Check arguments, URLs and files for secrets.',
      ),
      onInspectChanges: () => _selectDestination(
        HubDestination.changes,
        changesMode: DiffCompareMode.uncommitted,
      ),
      loadWarningBanner: () async {
        final remoteCatAt = await hub.peekRemoteCatalogUploadedAt();
        final localCatAt = hub.webDavSync.catalogUploadedAt;
        if (remoteCatAt != null &&
            (localCatAt == null || remoteCatAt.isAfter(localCatAt))) {
          return tr(
            '远端 MCP 清单似乎比本机更新（${formatPackageTime(remoteCatAt)}），建议先点「合并 Hub 配置」再上传。',
            'Remote Catalog appears newer (${formatPackageTime(remoteCatAt)}). Consider running “Merge Hub configuration” before uploading.',
          );
        }
        return null;
      },
    );
    if (!confirmed || !mounted) return;
    final result = await hub.hubConfiguration.upload();
    if (!mounted) return;
    showHubNotice(context, message: result.message, ok: result.ok);
  }

  Future<void> _runApplyFolderResources(HubController hub) async {
    if (!mounted) return;
    final confirmed = await confirmFolderResourcesApply(
      context,
      onInspectChanges: () => _selectDestination(
        HubDestination.changes,
        changesMode: DiffCompareMode.pendingApply,
      ),
    );
    if (!confirmed || !mounted) return;
    final result = await hub.applyAllResourcesFromCache();
    if (!mounted) return;
    showHubNotice(context, message: result.message, ok: result.ok);
  }

  Future<void> _runConvertFolderResources(HubController hub) async {
    final result = await hub.convertAllResourcesFromCursor();
    if (!mounted) return;
    showHubNotice(context, message: result.message, ok: result.ok);
  }

  Future<void> _runWriteToClients(HubController hub) async {
    final result = await hub.configureAllClients();
    if (!mounted) return;
    showHubNotice(context, message: result.message, ok: result.ok);
  }

  Future<void> _handleWorkbenchPopInvoked(bool didPop, Object? _) async {
    if (didPop || _popWarningOpen || !mounted) return;
    _popWarningOpen = true;
    try {
      final confirm = await showDialog<bool>(
        context: context,
        builder: (dialogCtx) => AlertDialog(
          title: Text(tr('同步正在进行中', 'Sync in progress')),
          content: Text(
            tr(
              '当前仍有同步或传输任务正在运行，确定要离开工作台吗？',
              'A sync or transfer task is currently running. Leave the workbench anyway?',
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogCtx).pop(false),
              child: Text(tr('继续等待', 'Wait')),
            ),
            FilledButton(
              onPressed: () => Navigator.of(dialogCtx).pop(true),
              child: Text(tr('仍然离开', 'Leave anyway')),
            ),
          ],
        ),
      );
      if (confirm == true && mounted && Navigator.of(context).canPop()) {
        Navigator.of(context).pop();
      }
    } finally {
      _popWarningOpen = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final loading = context.select<HubController, bool>((hub) => hub.loading);
    final serverCount = context.select<HubController, int>(
      (hub) => hub.servers.length,
    );
    final webDavReady = context.select<HubController, bool>(
      (hub) => hub.isWebDavReady,
    );
    final operationLogs = context.select<HubController, OperationLogStore>(
      (hub) => hub.operationLogs,
    );
    final changeDiff = context.select<HubController, ChangeDiffService>(
      (hub) => hub.changeDiff,
    );
    final hubConfig = context.select<HubController, HubConfigurationSession>(
      (hub) => hub.hubConfiguration,
    );
    final webDavSync = context.select<HubController, WebDavSyncService>(
      (hub) => hub.webDavSync,
    );
    final skillSync = context.select<HubController, SkillSyncService>(
      (hub) => hub.skillSync,
    );
    final pluginSync = context
        .select<HubController, AntigravityPluginSyncService>(
          (hub) => hub.antigravityPlugins,
        );
    final refreshCounts = context.read<HubController>().refreshCursorItemCounts;

    return Scaffold(
      body: AnimatedSwitcher(
        duration: AppMotion.durationOf(context, AppMotion.standard),
        switchInCurve: AppMotion.emphasized,
        switchOutCurve: Curves.easeInCubic,
        child: loading
            ? const Center(
                key: ValueKey('loading'),
                child: CircularProgressIndicator(),
              )
            : ListenableBuilder(
                key: const ValueKey('workbench'),
                listenable: Listenable.merge([
                  hubConfig,
                  webDavSync,
                  skillSync,
                  pluginSync,
                ]),
                builder: (context, child) {
                  final isSyncBusy = context.read<HubController>().isSyncBusy;
                  return PopScope(
                    canPop: !isSyncBusy,
                    onPopInvokedWithResult: _handleWorkbenchPopInvoked,
                    child: child!,
                  );
                },
                child: CallbackShortcuts(
                  bindings: <ShortcutActivator, VoidCallback>{
                    const SingleActivator(
                      LogicalKeyboardKey.keyK,
                      control: true,
                    ): () => unawaited(_openCommandPalette()),
                    const SingleActivator(
                      LogicalKeyboardKey.keyK,
                      meta: true,
                    ): () => unawaited(_openCommandPalette()),
                  },
                  child: Shortcuts(
                    shortcuts: const <ShortcutActivator, Intent>{
                      SingleActivator(LogicalKeyboardKey.digit1, control: true):
                          _NavIntent(HubDestination.sync),
                      SingleActivator(LogicalKeyboardKey.digit2, control: true):
                          _NavIntent(HubDestination.changes),
                      SingleActivator(LogicalKeyboardKey.digit3, control: true):
                          _NavIntent(HubDestination.mcp),
                      SingleActivator(LogicalKeyboardKey.digit4, control: true):
                          _NavIntent(HubDestination.logs),
                      SingleActivator(LogicalKeyboardKey.digit5, control: true):
                          _NavIntent(HubDestination.settings),
                    },
                    child: Actions(
                      actions: <Type, Action<Intent>>{
                        _NavIntent: CallbackAction<_NavIntent>(
                          onInvoke: (intent) {
                            _selectDestination(intent.destination);
                            return null;
                          },
                        ),
                      },
                      child: Focus(
                        autofocus: true,
                        skipTraversal: true,
                        child: LayoutBuilder(
                      builder: (context, constraints) {
                        final compact = constraints.maxWidth < 780;
                        return Row(
                          children: [
                            ListenableBuilder(
                              listenable: Listenable.merge([
                                operationLogs,
                                changeDiff,
                              ]),
                              builder: (context, _) => AppSidebar(
                                selected: _selected,
                                onSelect: (dest) => _selectDestination(dest),
                                compact: compact,
                                serverCount: serverCount,
                                logFailureCount: operationLogs.failureCount,
                                pendingChangeCount:
                                    changeDiff.uncommittedChangeCount,
                                webDavReady: webDavReady,
                                operationLogs: operationLogs,
                                onOpenWebDavSettings: () => _selectDestination(
                                  HubDestination.settings,
                                  settingsTab: 1,
                                ),
                              ),
                            ),
                            const VerticalDivider(width: 1),
                            Expanded(
                              child: CursorCountRefreshScope(
                                refresh: refreshCounts,
                                child: IndexedStack(
                                  index: _selected.index,
                                  children: [
                                    _visited.contains(HubDestination.sync)
                                        ? SyncHubView(
                                            onOpenMcp: () => _selectDestination(
                                              HubDestination.mcp,
                                            ),
                                            onOpenLogs: () =>
                                                _selectDestination(
                                                  HubDestination.logs,
                                                ),
                                            onOpenChanges: (mode) =>
                                                _selectDestination(
                                                  HubDestination.changes,
                                                  changesMode: mode,
                                                ),
                                            onOpenWebDavSettings: () =>
                                                _selectDestination(
                                                  HubDestination.settings,
                                                  settingsTab: 1,
                                                ),
                                          )
                                        : const SizedBox.shrink(),
                                    _visited.contains(HubDestination.changes)
                                        ? ChangeDiffScreen(
                                            initialMode: _changesInitialMode,
                                            navToken: _changesNavToken,
                                          )
                                        : const SizedBox.shrink(),
                                    _visited.contains(HubDestination.mcp)
                                        ? const McpWorkbenchView()
                                        : const SizedBox.shrink(),
                                    _visited.contains(HubDestination.logs)
                                        ? const OperationLogsScreen(
                                            embedded: true,
                                          )
                                        : const SizedBox.shrink(),
                                    _visited.contains(HubDestination.settings)
                                        ? SettingsHubView(
                                            initialTab: _settingsInitialTab,
                                            navToken: _settingsNavToken,
                                          )
                                        : const SizedBox.shrink(),
                                  ],
                                ),
                              ),
                            ),
                          ],
                        );
                      },
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
    );
  }
}

class _NavIntent extends Intent {
  const _NavIntent(this.destination);

  final HubDestination destination;
}

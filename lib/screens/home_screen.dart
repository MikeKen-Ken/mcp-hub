import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../common/app_motion.dart';
import '../controllers/hub_controller.dart';
import '../features/app_update/app_update_screen.dart';
import '../features/change_diff/change_diff.dart';
import '../features/hub_configuration/widgets/sync_hub_view.dart';
import '../features/local_mcp/mcp_workbench_view.dart';
import '../features/operation_logs/operation_logs.dart';
import '../features/sync_status/sync_status.dart';
import '../widgets/app_sidebar.dart';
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

  @override
  Widget build(BuildContext context) {
    final loading = context.select<HubController, bool>((hub) => hub.loading);
    final serverCount = context.select<HubController, int>(
      (hub) => hub.servers.length,
    );
    final failureCount = context.select<HubController, int>(
      (hub) => hub.operationLogs.failureCount,
    );
    final changeCount = context.select<HubController, int>(
      (hub) => hub.uncommittedChangeCount,
    );
    final webDavReady = context.select<HubController, bool>(
      (hub) => hub.isWebDavReady,
    );
    final refreshCounts = context.read<HubController>().refreshCursorItemCounts;
    final operationLogs = context.read<HubController>().operationLogs;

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
            : Shortcuts(
                key: const ValueKey('workbench'),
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
                  child: LayoutBuilder(
                    builder: (context, constraints) {
                      final compact = constraints.maxWidth < 780;
                      return Row(
                        children: [
                          AppSidebar(
                            selected: _selected,
                            onSelect: (dest) => _selectDestination(dest),
                            compact: compact,
                            serverCount: serverCount,
                            logFailureCount: failureCount,
                            pendingChangeCount: changeCount,
                            webDavReady: webDavReady,
                            operationLogs: operationLogs,
                            onOpenWebDavSettings: () => _selectDestination(
                              HubDestination.settings,
                              settingsTab: 1,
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
                                          onOpenLogs: () => _selectDestination(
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
    );
  }
}

class _NavIntent extends Intent {
  const _NavIntent(this.destination);

  final HubDestination destination;
}

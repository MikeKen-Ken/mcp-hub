import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mcp_hub/app.dart';
import 'package:mcp_hub/common/app_locale.dart';
import 'package:mcp_hub/common/process_runner.dart';
import 'package:mcp_hub/controllers/hub_controller.dart';
import 'package:mcp_hub/features/change_diff/change_diff.dart';
import 'package:mcp_hub/features/hub_configuration/widgets/catalog_sync_card.dart';
import 'package:mcp_hub/features/hub_configuration/widgets/folder_resource_sync_card.dart';
import 'package:mcp_hub/features/hub_configuration/widgets/hub_configuration_bulk_card.dart';
import 'package:mcp_hub/features/operation_logs/operation_logs.dart';
import 'package:mcp_hub/features/sync_status/sync_status.dart';
import 'package:mcp_hub/models/mcp_server_entry.dart';
import 'package:mcp_hub/models/mcp_transport.dart';
import 'package:mcp_hub/services/hub_mcp_constants.dart';
import 'package:mcp_hub/services/mcp_catalog_store.dart';
import 'package:mcp_hub/services/mcp_paths_io.dart';
import 'package:mcp_hub/services/mcp_process_manager.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _CountingChangeDiffService extends ChangeDiffService {
  _CountingChangeDiffService({required super.loadServers});

  int computeUncommittedCalls = 0;

  @override
  Future<DiffSummary> computeUncommittedDiff({bool silent = false}) {
    computeUncommittedCalls++;
    return super.computeUncommittedDiff(silent: silent);
  }
}

class _SpyProcessManager extends McpProcessManager {
  final List<String> startedIds = [];

  @override
  Future<McpProcessState> start(McpServerEntry server) async {
    startedIds.add(server.id);
    return const McpProcessState(status: McpProcessStatus.running, pid: 12345);
  }
}

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await AppLocale.setLanguage(AppLanguage.zh);
    ProcessRunner.clearWindowsExecutableCache();
  });

  test('CursorItemCounts implements value equality and hashCode', () {
    const a = CursorItemCounts(
      mcp: 2,
      skills: 5,
      commands: 1,
      rules: 3,
      hooks: 4,
    );
    const b = CursorItemCounts(
      mcp: 2,
      skills: 5,
      commands: 1,
      rules: 3,
      hooks: 4,
    );
    const c = CursorItemCounts(
      mcp: 2,
      skills: 6,
      commands: 1,
      rules: 3,
      hooks: 4,
    );
    expect(a, equals(b));
    expect(a.hashCode, equals(b.hashCode));
    expect(a, isNot(equals(c)));
  });

  test('LastSyncAttemptStore notifies listeners when attempts update', () async {
    final store = LastSyncAttemptStore();
    var notifications = 0;
    store.addListener(() => notifications++);

    await store.record(LastSyncAttemptKeys.catalog, ok: true);
    expect(notifications, 1);
    expect(store.get(LastSyncAttemptKeys.catalog)?.ok, isTrue);

    await store.record(LastSyncAttemptKeys.catalog, ok: false);
    expect(notifications, 2);
    expect(store.get(LastSyncAttemptKeys.catalog)?.ok, isFalse);
  });

  testWidgets(
    'B5: appending 1 log triggers 0 rebuilds on unrelated cards and offscreen logs',
    (tester) async {
      final temp = Directory.systemTemp.createTempSync('perf_b5_log_');
      addTearDown(() {
        if (temp.existsSync()) temp.deleteSync(recursive: true);
      });

      await tester.binding.setSurfaceSize(const Size(1280, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final logs = OperationLogStore(persistToFile: false);
      late HubController hub;
      McpPaths.withProfile(temp, () {
        hub = HubController(
          operationLogStore: logs,
          initiallyLoading: false,
        );
      });
      addTearDown(hub.dispose);

      await tester.pumpWidget(
        ChangeNotifierProvider.value(value: hub, child: const McpHubApp()),
      );
      await tester.pump(const Duration(milliseconds: 300));

      // Visit Logs and Backup tabs so IndexedStack keeps OperationLogsScreen mounted offscreen.
      await tester.tap(find.text('操作日志').first);
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.text('设置与备份').first);
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.text('配置备份'));
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.text('同步中心').first);
      await tester.pump(const Duration(milliseconds: 300));

      final tracked = <Type, int>{
        HubConfigurationBulkCard: 0,
        CatalogSyncCard: 0,
        FolderResourceSyncCard: 0,
        OperationLogsScreen: 0,
      };
      final oldOnRebuild = debugOnRebuildDirtyWidget;
      debugOnRebuildDirtyWidget = (Element e, bool builtOnce) {
        final t = e.widget.runtimeType;
        if (tracked.containsKey(t)) {
          tracked[t] = tracked[t]! + 1;
        }
        oldOnRebuild?.call(e, builtOnce);
      };
      addTearDown(() => debugOnRebuildDirtyWidget = oldOnRebuild);

      await logs.append(
        OperationLogEntry(
          id: 'b5-log-1',
          timestamp: DateTime.now(),
          category: OperationLogCategory.sync,
          status: OperationLogStatus.success,
          action: '探针日志',
          summary: '单条日志不应触发无关卡片重建',
          detail: 'probe',
        ),
      );
      await tester.pump();

      expect(tracked[HubConfigurationBulkCard], 0);
      expect(tracked[CatalogSyncCard], 0);
      expect(tracked[FolderResourceSyncCard], 0);
      expect(tracked[OperationLogsScreen], 0);
    },
  );

  testWidgets('B5: identical CursorItemCounts triggers 0 rebuilds', (
    tester,
  ) async {
    final temp = Directory.systemTemp.createTempSync('perf_b5_counts_');
    addTearDown(() {
      if (temp.existsSync()) temp.deleteSync(recursive: true);
    });

    await tester.binding.setSurfaceSize(const Size(1280, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    await McpPaths.withProfile(temp, () async {
      final logs = OperationLogStore(persistToFile: false);
      final hub = HubController(
        operationLogStore: logs,
        initiallyLoading: false,
      );
      addTearDown(hub.dispose);

      await tester.pumpWidget(
        ChangeNotifierProvider.value(value: hub, child: const McpHubApp()),
      );
      await tester.runAsync(() async {
        await hub.refreshCursorItemCounts();
        await Future<void>.delayed(const Duration(milliseconds: 100));
      });
      await tester.pumpAndSettle();

      var totalRebuilds = 0;
      final tracked = <Type, int>{
        HubConfigurationBulkCard: 0,
        CatalogSyncCard: 0,
        FolderResourceSyncCard: 0,
        OperationLogsScreen: 0,
      };
      final oldOnRebuild = debugOnRebuildDirtyWidget;
      debugOnRebuildDirtyWidget = (Element e, bool builtOnce) {
        totalRebuilds++;
        final t = e.widget.runtimeType;
        if (tracked.containsKey(t)) {
          tracked[t] = tracked[t]! + 1;
        }
        oldOnRebuild?.call(e, builtOnce);
      };
      addTearDown(() => debugOnRebuildDirtyWidget = oldOnRebuild);

      await tester.runAsync(() => hub.refreshCursorItemCounts());
      await tester.pump();

      expect(totalRebuilds, 0);
      expect(tracked[HubConfigurationBulkCard], 0);
      expect(tracked[CatalogSyncCard], 0);
      expect(tracked[FolderResourceSyncCard], 0);
    });
  });

  test('B5: cold start triggers exactly 1 Diff scan via trailing debounce', () async {
    final temp = await Directory.systemTemp.createTemp('perf_b5_cold_');
    addTearDown(() async {
      if (await temp.exists()) await temp.delete(recursive: true);
    });

    late HubController hub;
    late _CountingChangeDiffService diff;
    await McpPaths.withProfile(temp, () async {
      final catalogStore = McpCatalogStore();
      await catalogStore.save([
        const McpServerEntry(
          id: HubMcpConstants.serverKey,
          name: 'Agent Hub',
          transport: McpTransport.http,
          enabled: false,
          builtIn: true,
        ),
      ]);

      final logs = OperationLogStore(persistToFile: false);
      diff = _CountingChangeDiffService(
        loadServers: () async => List<McpServerEntry>.from(hub.servers),
      );
      hub = HubController(
        catalogStore: catalogStore,
        operationLogStore: logs,
        changeDiffService: diff,
      );
      addTearDown(hub.dispose);

      await hub.load();
      await Future<void>.delayed(const Duration(milliseconds: 350));
      expect(diff.computeUncommittedCalls, 1);
    });
  });

  test(
    'uncloned git server skips auto-start and setEnabled spawn, editServer updates catalog',
    () async {
      final temp = await Directory.systemTemp.createTemp('hub_uncloned_');
      addTearDown(() async {
        if (await temp.exists()) await temp.delete(recursive: true);
      });

      await McpPaths.withProfile(temp, () async {
        final spyPm = _SpyProcessManager();
        final catalogStore = McpCatalogStore();
        final uncloned = McpServerEntry(
          id: 'remote-git-mcp',
          name: 'Remote Git MCP',
          transport: McpTransport.stdio,
          repoUrl: 'https://github.com/example/remote-git-mcp.git',
          localPath: p.join(McpPaths.serversRoot, 'remote-git-mcp'),
          command: 'node',
          args: const ['index.js'],
          enabled: true,
          autoStart: true,
        );
        await catalogStore.save([
          const McpServerEntry(
            id: HubMcpConstants.serverKey,
            name: 'Agent Hub',
            transport: McpTransport.http,
            enabled: false,
            builtIn: true,
          ),
          uncloned,
        ]);

        final hub = HubController(
          catalogStore: catalogStore,
          processManager: spyPm,
          operationLogStore: OperationLogStore(persistToFile: false),
        );
        addTearDown(hub.dispose);

        await hub.load();
        expect(hub.isNeedsClone(uncloned), isTrue);
        expect(spyPm.startedIds, isNot(contains('remote-git-mcp')));

        await hub.setEnabled('remote-git-mcp', true);
        expect(spyPm.startedIds, isNot(contains('remote-git-mcp')));

        await hub.editServer(
          uncloned.copyWith(
            name: 'Renamed MCP',
            env: {'API_TOKEN': 'abc'},
            notes: 'updated',
          ),
        );
        final edited = hub.serverById('remote-git-mcp')!;
        expect(edited.name, 'Renamed MCP');
        expect(edited.env['API_TOKEN'], 'abc');
        expect(edited.notes, 'updated');
      });
    },
  );

  test(
    'ProcessRunner.resolveWindowsExecutableAsync caches lookups and clears cleanly',
    () async {
      final result1 = await ProcessRunner.resolveWindowsExecutableAsync(
        'nonexistent_mcp_probe_cmd_xyz',
      );
      expect(result1, isNull);
      final result2 = await ProcessRunner.resolveWindowsExecutableAsync(
        'nonexistent_mcp_probe_cmd_xyz',
      );
      expect(result2, isNull);
      ProcessRunner.clearWindowsExecutableCache();

      if (Platform.isWindows) {
        final cmdSync = ProcessRunner.resolveWindowsExecutable('cmd');
        final cmdAsync = await ProcessRunner.resolveWindowsExecutableAsync('cmd');
        expect(cmdAsync, cmdSync);
        expect(cmdAsync, isNotNull);
      }
    },
  );
}

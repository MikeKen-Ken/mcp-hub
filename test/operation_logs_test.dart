import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mcp_hub/app.dart';
import 'package:mcp_hub/common/app_locale.dart';
import 'package:mcp_hub/controllers/hub_controller.dart';
import 'package:mcp_hub/controllers/hub_maintenance_actions.dart';
import 'package:mcp_hub/features/antigravity_plugins/antigravity_plugins.dart';
import 'package:mcp_hub/features/operation_logs/operation_logs.dart';
import 'package:mcp_hub/features/skill_sync/skill_sync.dart';
import 'package:mcp_hub/webdav/webdav_config.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await AppLocale.setLanguage(AppLanguage.zh);
  });

  group('AppLocale', () {
    test('默认使用简体中文，支持切换并持久化到 SharedPreferences', () async {
      await AppLocale.load();
      expect(AppLocale.current, AppLanguage.zh);
      expect(tr('中文', 'English'), '中文');

      await AppLocale.setLanguage(AppLanguage.en);
      expect(AppLocale.current, AppLanguage.en);
      expect(tr('中文', 'English'), 'English');

      await AppLocale.load();
      expect(AppLocale.current, AppLanguage.en);

      await AppLocale.setLanguage(AppLanguage.zh);
      expect(AppLocale.current, AppLanguage.zh);
    });
  });

  group('OperationLogStore & OperationLogRecorder', () {
    test('持久化写入、读取、最大条数裁剪与清空', () async {
      final temp = await Directory.systemTemp.createTemp('op_log_store_test_');
      addTearDown(() async {
        if (await temp.exists()) await temp.delete(recursive: true);
      });
      final logPath = p.join(temp.path, 'operation_logs.json');
      final store = OperationLogStore(maxEntries: 3, filePath: logPath);
      final recorder = OperationLogRecorder(store);

      await recorder.record(
        category: OperationLogCategory.sync,
        action: '下载 Skill',
        target: 'Cursor',
        ok: true,
        message: '已下载 3 个文件',
        pulledFiles: 3,
      );
      await recorder.record(
        category: OperationLogCategory.convert,
        action: '转换文件夹资源',
        target: '全部资源',
        ok: false,
        message: 'Codex：已转换 2 条 Rule；Open Code：失败（权限不足）',
        deployedFiles: 2,
      );
      await recorder.record(
        category: OperationLogCategory.apply,
        action: '应用文件夹资源',
        target: 'Cursor',
        ok: true,
        message: '已写入 5 个文件',
        deployedFiles: 5,
      );
      await recorder.record(
        category: OperationLogCategory.backup,
        action: '导出配置备份',
        target: 'backup.zip',
        ok: true,
        message: '备份已导出',
      );

      expect(store.entries.length, 3);
      expect(store.entries.first.action, '导出配置备份');
      expect(store.entries[1].category, OperationLogCategory.apply);
      expect(store.entries[2].status, OperationLogStatus.partial);
      expect(store.entries[2].detail, contains('\n'));

      final reloaded = OperationLogStore(maxEntries: 3, filePath: logPath);
      await reloaded.load();
      expect(reloaded.entries.length, 3);
      expect(reloaded.entries.first.action, '导出配置备份');
      expect(reloaded.entries[2].status, OperationLogStatus.partial);

      await reloaded.clear();
      expect(reloaded.entries, isEmpty);

      final afterClear = OperationLogStore(maxEntries: 3, filePath: logPath);
      await afterClear.load();
      expect(afterClear.entries, isEmpty);
    });
  });

  group('HubController 操作日志记录', () {
    test('记录未配置 WebDAV 时的下载/合并/上传及转换失败或成功结果', () async {
      final logStore = OperationLogStore(persistToFile: false);
      final hub = HubController(
        initiallyLoading: false,
        operationLogStore: logStore,
      );
      addTearDown(hub.dispose);

      // 1. 尝试下载（未配置 WebDAV -> 失败记录）
      hub.webDavConfig = WebDavConfig.empty;
      final dl = await hub.syncAllResourcesFromWebDav();
      expect(dl.ok, isFalse);

      // 2. 尝试转换无对应目录的资源（Command -> Codex 失败记录）
      final cv = await hub.convertResourceFromCursor(
        AgentResourceKind.command,
        target: SkillTarget.codex,
      );
      expect(cv.ok, isFalse);

      // 3. 尝试 HubConfiguration 下载（未配置 WebDAV -> 失败记录）
      final bulk = await hub.hubConfiguration.download();
      expect(bulk.ok, isFalse);

      // 4. 尝试 Antigravity 插件下载/合并/上传（未配置 WebDAV -> 失败记录）
      final agyPull = await hub.pullAntigravityPluginsFromWebDav();
      expect(agyPull.ok, isFalse);
      final agyMerge = await hub.mergeAntigravityPluginsFromWebDav();
      expect(agyMerge.ok, isFalse);
      final agyPush = await hub.pushAntigravityPluginsToWebDav();
      expect(agyPush.ok, isFalse);

      // 5. 尝试手动同步 Catalog（未配置 WebDAV -> 失败记录）
      await hub.pullWebDavNow();

      expect(hub.operationLogs.entries.length, 7);
      expect(hub.operationLogs.entries[0].action, '下载 MCP 清单（覆盖本机）');
      expect(hub.operationLogs.entries[0].status, OperationLogStatus.failure);
      expect(hub.operationLogs.entries[1].target, 'Antigravity');
      expect(hub.operationLogs.entries[1].status, OperationLogStatus.failure);
      expect(hub.operationLogs.entries[2].target, 'Antigravity');
      expect(hub.operationLogs.entries[3].target, 'Antigravity');
      expect(
        hub.operationLogs.entries[4].category,
        OperationLogCategory.sync,
      );
      expect(
        hub.operationLogs.entries[5].category,
        OperationLogCategory.convert,
      );
      expect(hub.operationLogs.entries[5].status, OperationLogStatus.failure);
      expect(
        hub.operationLogs.entries[6].category,
        OperationLogCategory.sync,
      );
    });

    test('HubMaintenanceActions 记录 Antigravity 应用与多余 Skill 清理日志', () async {
      final temp = await Directory.systemTemp.createTemp('hub_maint_logs_');
      addTearDown(() async {
        if (await temp.exists()) await temp.delete(recursive: true);
      });

      final pluginsDir = Directory(p.join(temp.path, 'plugins'))..createSync();
      final cacheDir = Directory(p.join(temp.path, 'cache'))..createSync();
      final cachedPlugin = Directory(p.join(cacheDir.path, 'demo-plugin'))
        ..createSync();
      File(
        p.join(cachedPlugin.path, 'plugin.json'),
      ).writeAsStringSync('{"name":"demo-plugin"}');

      final orphanDir = Directory(p.join(temp.path, 'agy_skills', 'old-skill'))
        ..createSync(recursive: true);
      File(p.join(orphanDir.path, 'SKILL.md')).writeAsStringSync('# old');

      final logStore = OperationLogStore(persistToFile: false);
      final recorder = OperationLogRecorder(logStore);
      final agyService = AntigravityPluginSyncService(
        loadConfig: () async => WebDavConfig.empty,
        pluginsDirProvider: () => pluginsDir.path,
        cacheDirProvider: () => cacheDir.path,
      );
      String? lastMessage;
      final actions = HubMaintenanceActions(
        antigravityPlugins: agyService,
        logRecorder: recorder,
        setMessage: (msg) => lastMessage = msg,
        notify: () {},
        refreshCounts: () async {},
      );

      final applyRes = await actions.applyAntigravityPlugins();
      expect(applyRes.ok, isTrue, reason: applyRes.message);
      expect(lastMessage, applyRes.message);

      final cleanRes = await actions.cleanOrphanSkills(
        selectedEntries: [
          OrphanSkillEntry(
            name: 'old-skill',
            locations: [
              OrphanSkillLocation(
                target: SkillTarget.antigravity,
                path: orphanDir.path,
              ),
            ],
          ),
        ],
      );
      expect(cleanRes.ok, isTrue);
      expect(orphanDir.existsSync(), isFalse);

      expect(logStore.entries.length, 2);
      expect(logStore.entries[0].action, '清理多余 Skill');
      expect(logStore.entries[0].target, 'Antigravity');
      expect(logStore.entries[0].category, OperationLogCategory.apply);
      expect(logStore.entries[0].status, OperationLogStatus.success);
      expect(logStore.entries[0].deployedFiles, 1);
      expect(logStore.entries[0].packageCount, 1);

      expect(logStore.entries[1].action, '应用 Antigravity 插件与配置');
      expect(logStore.entries[1].target, 'Antigravity');
      expect(logStore.entries[1].category, OperationLogCategory.apply);
      expect(logStore.entries[1].status, OperationLogStatus.success);
      expect(logStore.entries[1].packageCount, 1);
    });

    testWidgets('AntigravityPluginsSyncCard 点击同步按钮会写入最近动态（operationLogs）', (
      tester,
    ) async {
      await tester.binding.setSurfaceSize(const Size(1280, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final temp = Directory.systemTemp.createTempSync('agy_card_logs_');
      addTearDown(() {
        if (temp.existsSync()) temp.deleteSync(recursive: true);
      });
      final pluginsDir = Directory(p.join(temp.path, 'plugins'))..createSync();
      final cacheDir = Directory(p.join(temp.path, 'cache'))..createSync();
      final cachedPlugin = Directory(p.join(cacheDir.path, 'demo-plugin'))
        ..createSync();
      File(
        p.join(cachedPlugin.path, 'plugin.json'),
      ).writeAsStringSync('{"name":"demo-plugin"}');

      final logStore = OperationLogStore(persistToFile: false);
      final agyService = AntigravityPluginSyncService(
        loadConfig: () async => WebDavConfig.empty,
        pluginsDirProvider: () => pluginsDir.path,
        cacheDirProvider: () => cacheDir.path,
      );
      await tester.runAsync(agyService.initialize);

      final hub = HubController(
        initiallyLoading: false,
        operationLogStore: logStore,
        antigravityPluginSync: agyService,
      );
      addTearDown(hub.dispose);

      await tester.pumpWidget(
        ChangeNotifierProvider.value(
          value: hub,
          child: const MaterialApp(
            home: Scaffold(
              body: SingleChildScrollView(child: AntigravityPluginsSyncCard()),
            ),
          ),
        ),
      );
      await tester.pump();

      await tester.ensureVisible(find.text('应用到 Antigravity'));
      await tester.tap(find.text('应用到 Antigravity'));
      // Real filesystem I/O can take longer on shared Windows runners.
      final deadline = Stopwatch()..start();
      while (hub.operationLogs.entries.isEmpty &&
          deadline.elapsed < const Duration(seconds: 15)) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump();
      }

      expect(hub.operationLogs.entries, isNotEmpty);
      expect(hub.operationLogs.entries.first.action, '应用 Antigravity 插件与配置');
      expect(hub.operationLogs.entries.first.target, 'Antigravity');
      expect(hub.operationLogs.entries.first.status, OperationLogStatus.success);
    });

    testWidgets('OperationLogsScreen 展示分类、状态筛选与详情展开', (tester) async {
      final store = OperationLogStore(persistToFile: false);
      final recorder = OperationLogRecorder(store);
      await recorder.record(
        category: OperationLogCategory.sync,
        action: '上传 Hub 配置',
        target: 'Hub 配置',
        ok: true,
        message: '已上传 12 个文件',
        pushedFiles: 12,
        durationMs: 320,
      );
      await recorder.record(
        category: OperationLogCategory.convert,
        action: '转换文件夹资源',
        target: '全部资源',
        ok: false,
        message: 'Codex：已转换 2 个；Open Code：失败（路径无效）',
        deployedFiles: 2,
        durationMs: 145,
      );

      final hub = HubController(
        initiallyLoading: false,
        operationLogStore: store,
      );
      addTearDown(hub.dispose);

      await tester.pumpWidget(
        ChangeNotifierProvider.value(
          value: hub,
          child: const MaterialApp(home: OperationLogsScreen()),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.textContaining('上传 Hub 配置'), findsOneWidget);
      expect(find.textContaining('转换文件夹资源'), findsOneWidget);
      expect(find.text('部分失败'), findsOneWidget);
      expect(find.text('成功'), findsOneWidget);

      // 按「资源转换」分类筛选
      await tester.tap(find.widgetWithText(ChoiceChip, '资源转换'));
      await tester.pumpAndSettle();
      expect(find.textContaining('转换文件夹资源'), findsOneWidget);
      expect(find.textContaining('上传 Hub 配置'), findsNothing);

      // 展开查看逐项详情
      await tester.tap(find.textContaining('转换文件夹资源'));
      await tester.pumpAndSettle();
      expect(find.textContaining('Open Code：失败（路径无效）'), findsOneWidget);
      expect(find.text('复制详情'), findsOneWidget);
    });
  });

  group('SidebarRecentLogsPanel 侧边栏最近日志', () {
    testWidgets('侧边栏展示空态并随日志写入实时更新，支持点击查看详情与跳转全部日志', (tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 860));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final store = OperationLogStore(persistToFile: false);
      final recorder = OperationLogRecorder(store);
      final hub = HubController(
        initiallyLoading: false,
        operationLogStore: store,
      );
      addTearDown(hub.dispose);

      await tester.pumpWidget(
        ChangeNotifierProvider.value(
          value: hub,
          child: const McpHubApp(),
        ),
      );
      await tester.pumpAndSettle();

      // 首页不再在底部渲染冗余的 RecentOperationLogsCard
      expect(find.byType(RecentOperationLogsCard), findsNothing);
      expect(find.byType(SidebarRecentLogsPanel), findsOneWidget);
      expect(find.text('最近日志'), findsOneWidget);
      expect(find.textContaining('暂无操作记录'), findsOneWidget);

      // 实时追加三条不同状态日志：成功、部分失败、失败
      await recorder.record(
        category: OperationLogCategory.sync,
        action: '上传 Hub 配置',
        target: 'WebDAV',
        ok: true,
        message: '已上传 8 个配置包',
        pushedFiles: 8,
        durationMs: 420,
      );
      await recorder.record(
        category: OperationLogCategory.convert,
        action: '转换文件夹资源',
        target: '全部资源',
        ok: false,
        message: 'Codex：已转换 3 条；Open Code：失败（目录无权限）',
        deployedFiles: 3,
        durationMs: 180,
      );
      await recorder.record(
        category: OperationLogCategory.apply,
        action: '应用 Antigravity 插件',
        target: 'Antigravity',
        ok: false,
        message: '目标进程占用，部分文件写入失败',
        durationMs: 95,
      );
      await tester.pumpAndSettle();

      final panelFinder = find.byType(SidebarRecentLogsPanel);
      expect(find.textContaining('暂无操作记录'), findsNothing);
      expect(
        find.descendant(of: panelFinder, matching: find.text('全部 3')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: panelFinder, matching: find.text('上传 Hub 配置')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: panelFinder, matching: find.text('转换文件夹资源')),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: panelFinder,
          matching: find.text('应用 Antigravity 插件'),
        ),
        findsOneWidget,
      );

      // 点击某条日志打开详情弹窗
      await tester.tap(
        find.descendant(of: panelFinder, matching: find.text('转换文件夹资源')),
      );
      await tester.pumpAndSettle();
      expect(find.text('转换文件夹资源 · 全部资源'), findsOneWidget);
      expect(find.textContaining('Open Code：失败（目录无权限）'), findsOneWidget);
      expect(find.text('复制详情'), findsOneWidget);
      expect(find.text('查看全部日志'), findsOneWidget);

      // 点击「查看全部日志」跳转到日志中心页
      await tester.tap(find.text('查看全部日志'));
      await tester.pumpAndSettle();
      expect(find.text('全部类型'), findsOneWidget);

      // 切回同步中心，再直接点击侧边栏「全部 3」跳转
      await tester.tap(find.text('同步中心').first);
      await tester.pumpAndSettle();
      await tester.tap(find.text('全部 3'));
      await tester.pumpAndSettle();
      expect(find.text('全部类型'), findsOneWidget);
    });

    testWidgets('窄窗口与矮桌面窗口下侧边栏自适应且无布局溢出', (tester) async {
      final store = OperationLogStore(persistToFile: false);
      final recorder = OperationLogRecorder(store);
      await recorder.record(
        category: OperationLogCategory.sync,
        action: '下载 Skill',
        target: 'Cursor',
        ok: true,
        message: '已下载 4 个文件',
      );
      final hub = HubController(
        initiallyLoading: false,
        operationLogStore: store,
      );
      addTearDown(hub.dispose);

      await tester.binding.setSurfaceSize(const Size(640, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(
        ChangeNotifierProvider.value(
          value: hub,
          child: const McpHubApp(),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(SidebarRecentLogsPanel), findsNothing);
      expect(tester.takeException(), isNull);

      await tester.binding.setSurfaceSize(const Size(1280, 420));
      await tester.pumpAndSettle();
      expect(find.byType(SidebarRecentLogsPanel), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });
}

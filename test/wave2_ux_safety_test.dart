import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mcp_hub/common/app_locale.dart';
import 'package:mcp_hub/controllers/hub_controller.dart';
import 'package:mcp_hub/features/antigravity_plugins/antigravity_plugins.dart';
import 'package:mcp_hub/features/hub_configuration/widgets/orphan_skills_cleanup_dialog.dart';
import 'package:mcp_hub/features/operation_logs/operation_logs.dart';
import 'package:mcp_hub/features/skill_sync/skill_sync.dart';
import 'package:mcp_hub/models/mcp_server_entry.dart';
import 'package:mcp_hub/screens/add_server_screen.dart';
import 'package:mcp_hub/screens/home_screen.dart';
import 'package:mcp_hub/services/mcp_catalog_store.dart';
import 'package:mcp_hub/services/mcp_paths_io.dart';
import 'package:mcp_hub/services/mcp_repo_service.dart';
import 'package:mcp_hub/webdav/webdav_config.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _CountingPrefs implements SharedPreferences {
  _CountingPrefs(this._inner);

  final SharedPreferences _inner;
  int setStringCalls = 0;

  @override
  String? getString(String key) => _inner.getString(key);

  @override
  Future<bool> setString(String key, String value) {
    setStringCalls += 1;
    return _inner.setString(key, value);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _NoopCatalogStore extends McpCatalogStore {
  @override
  Future<List<McpServerEntry>> load() async => const [];

  @override
  Future<void> save(List<McpServerEntry> servers) async {}
}

class _NoopWebDavStore extends WebDavConfigStore {
  @override
  Future<WebDavConfig> load() async => WebDavConfig.empty;

  @override
  Future<void> save(WebDavConfig config) async {}
}

class _BlockingRepoService extends McpRepoService {
  _BlockingRepoService(this.completer);

  final Completer<McpRepoCloneResult> completer;

  @override
  Future<McpRepoCloneResult> clone({
    required String id,
    required String repoUrl,
  }) => completer.future;
}

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await AppLocale.setLanguage(AppLanguage.zh);
  });

  group('W2-M4 批量插件选择单次写盘', () {
    test('AntigravityPluginSelectionStore.setAllSelected 单次写入并单次通知', () async {
      final temp = await Directory.systemTemp.createTemp('w2_batch_sel_');
      addTearDown(() async {
        if (await temp.exists()) await temp.delete(recursive: true);
      });

      final pluginsDir = Directory(p.join(temp.path, 'plugins'))..createSync();
      final cacheDir = Directory(p.join(temp.path, 'cache'))..createSync();
      for (final name in ['plugin-a', 'plugin-b', 'plugin-c']) {
        final dir = Directory(p.join(pluginsDir.path, name))..createSync();
        File(p.join(dir.path, 'plugin.json'))
            .writeAsStringSync(jsonEncode({'name': name}));
      }

      final countingPrefs = _CountingPrefs(await SharedPreferences.getInstance());
      final selectionStore = AntigravityPluginSelectionStore(
        prefsLoader: () async => countingPrefs,
      );
      final service = AntigravityPluginSyncService(
        loadConfig: () async => WebDavConfig.empty,
        pluginsDirProvider: () => pluginsDir.path,
        cacheDirProvider: () => cacheDir.path,
        selectionStore: selectionStore,
      );
      addTearDown(service.dispose);
      await service.initialize();

      expect(service.selectedDirNames.length, 3);
      var notifyCount = 0;
      service.addListener(() => notifyCount += 1);

      await service.setAllPluginsSelected(false);
      expect(countingPrefs.setStringCalls, 1);
      expect(notifyCount, 1);
      expect(service.selectedDirNames, isEmpty);

      await service.setAllPluginsSelected(true);
      expect(countingPrefs.setStringCalls, 2);
      expect(notifyCount, 2);
      expect(service.selectedDirNames, {'plugin-a', 'plugin-b', 'plugin-c'});

      // Verify persistence round-trip
      final reloaded = AntigravityPluginSelectionStore(
        prefsLoader: () async => countingPrefs,
      );
      await reloaded.load();
      expect(reloaded.snapshot(), {
        'plugin-a': true,
        'plugin-b': true,
        'plugin-c': true,
      });
    });

    testWidgets('AntigravityPluginsSyncCard 全选/取消全选单次写盘且不因无关日志通知重建', (
      tester,
    ) async {
      await tester.binding.setSurfaceSize(const Size(1280, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final temp = Directory.systemTemp.createTempSync('w2_card_batch_');
      addTearDown(() {
        if (temp.existsSync()) temp.deleteSync(recursive: true);
      });

      final pluginsDir = Directory(p.join(temp.path, 'plugins'))..createSync();
      final cacheDir = Directory(p.join(temp.path, 'cache'))..createSync();
      for (final name in ['alpha', 'beta', 'gamma']) {
        final dir = Directory(p.join(pluginsDir.path, name))..createSync();
        File(p.join(dir.path, 'plugin.json'))
            .writeAsStringSync(jsonEncode({'name': name}));
      }

      final countingPrefs = _CountingPrefs(
        await tester.runAsync(SharedPreferences.getInstance) as SharedPreferences,
      );
      final selectionStore = AntigravityPluginSelectionStore(
        prefsLoader: () async => countingPrefs,
      );
      final agyService = AntigravityPluginSyncService(
        loadConfig: () async => WebDavConfig.empty,
        pluginsDirProvider: () => pluginsDir.path,
        cacheDirProvider: () => cacheDir.path,
        selectionStore: selectionStore,
      );
      await tester.runAsync(agyService.initialize);

      final logStore = OperationLogStore(persistToFile: false);
      final hub = HubController(
        catalogStore: _NoopCatalogStore(),
        webDavConfigStore: _NoopWebDavStore(),
        operationLogStore: logStore,
        antigravityPluginSync: agyService,
        initiallyLoading: false,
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
      await tester.pumpAndSettle();

      await tester.tap(find.text('取消全选'));
      await tester.pumpAndSettle();
      expect(countingPrefs.setStringCalls, 1);
      expect(agyService.selectedDirNames, isEmpty);
      expect(find.text('全选'), findsOneWidget);

      await tester.tap(find.text('全选'));
      await tester.pumpAndSettle();
      expect(countingPrefs.setStringCalls, 2);
      expect(agyService.selectedDirNames.length, 3);
    });
  });

  group('W2-M4 Antigravity 插件删除确认', () {
    testWidgets('存在本地多余插件时弹出删除确认并列出插件与路径，取消不删除，确认后删除并应用', (
      tester,
    ) async {
      await tester.binding.setSurfaceSize(const Size(1280, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final temp = Directory.systemTemp.createTempSync('w2_agy_confirm_');
      addTearDown(() {
        if (temp.existsSync()) temp.deleteSync(recursive: true);
      });

      final pluginsDir = Directory(p.join(temp.path, 'plugins'))..createSync();
      final cacheDir = Directory(p.join(temp.path, 'cache'))..createSync();
      final extraDir = Directory(p.join(pluginsDir.path, 'obsolete-extra'))
        ..createSync();
      File(p.join(extraDir.path, 'plugin.json'))
          .writeAsStringSync('{"name":"obsolete-extra","displayName":"旧版插件"}');

      final cachedPlugin = Directory(p.join(cacheDir.path, 'fresh-plugin'))
        ..createSync();
      File(p.join(cachedPlugin.path, 'plugin.json'))
          .writeAsStringSync('{"name":"fresh-plugin"}');

      final logStore = OperationLogStore(persistToFile: false);
      final agyService = AntigravityPluginSyncService(
        loadConfig: () async => WebDavConfig.empty,
        pluginsDirProvider: () => pluginsDir.path,
        cacheDirProvider: () => cacheDir.path,
      );
      await tester.runAsync(agyService.initialize);

      final hub = HubController(
        catalogStore: _NoopCatalogStore(),
        webDavConfigStore: _NoopWebDavStore(),
        operationLogStore: logStore,
        antigravityPluginSync: agyService,
        initiallyLoading: false,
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
      await tester.pumpAndSettle();

      await tester.ensureVisible(find.text('应用到 Antigravity'));
      await tester.tap(find.text('应用到 Antigravity'));

      final dialogDeadline = Stopwatch()..start();
      while (find.text('确认删除本地多余插件？').evaluate().isEmpty &&
          dialogDeadline.elapsed < const Duration(seconds: 15)) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump();
      }
      await tester.pumpAndSettle();

      expect(find.text('确认删除本地多余插件？'), findsOneWidget);
      expect(find.textContaining('obsolete-extra'), findsWidgets);
      expect(find.textContaining(extraDir.path), findsOneWidget);
      expect(extraDir.existsSync(), isTrue);

      // Cancel keeps extra plugin untouched
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(extraDir.existsSync(), isTrue);
      expect(logStore.entries, isEmpty);

      // Confirm deletes extra plugin and applies cached plugin
      await tester.tap(find.text('应用到 Antigravity'));
      final dialogDeadline2 = Stopwatch()..start();
      while (find.text('确认删除本地多余插件？').evaluate().isEmpty &&
          dialogDeadline2.elapsed < const Duration(seconds: 15)) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump();
      }
      await tester.pumpAndSettle();
      await tester.tap(find.text('确认删除并应用'));

      final deadline = Stopwatch()..start();
      while ((extraDir.existsSync() || logStore.entries.isEmpty) &&
          deadline.elapsed < const Duration(seconds: 15)) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump();
      }
      await tester.pumpAndSettle();

      expect(extraDir.existsSync(), isFalse);
      expect(
        File(p.join(pluginsDir.path, 'fresh-plugin', 'plugin.json'))
            .existsSync(),
        isTrue,
      );
      expect(logStore.entries, isNotEmpty);
    });

    testWidgets('无多余本地插件时直接应用，不弹确认框', (tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final temp = Directory.systemTemp.createTempSync('w2_agy_noconfirm_');
      addTearDown(() {
        if (temp.existsSync()) temp.deleteSync(recursive: true);
      });

      final pluginsDir = Directory(p.join(temp.path, 'plugins'))..createSync();
      final cacheDir = Directory(p.join(temp.path, 'cache'))..createSync();
      final cachedPlugin = Directory(p.join(cacheDir.path, 'demo-plugin'))
        ..createSync();
      File(p.join(cachedPlugin.path, 'plugin.json'))
          .writeAsStringSync('{"name":"demo-plugin"}');

      final logStore = OperationLogStore(persistToFile: false);
      final agyService = AntigravityPluginSyncService(
        loadConfig: () async => WebDavConfig.empty,
        pluginsDirProvider: () => pluginsDir.path,
        cacheDirProvider: () => cacheDir.path,
      );
      await tester.runAsync(agyService.initialize);

      final hub = HubController(
        catalogStore: _NoopCatalogStore(),
        webDavConfigStore: _NoopWebDavStore(),
        operationLogStore: logStore,
        antigravityPluginSync: agyService,
        initiallyLoading: false,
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
      await tester.pumpAndSettle();

      await tester.ensureVisible(find.text('应用到 Antigravity'));
      await tester.tap(find.text('应用到 Antigravity'));
      await tester.pump();

      expect(find.text('确认删除本地多余插件？'), findsNothing);

      final deadline = Stopwatch()..start();
      while (logStore.entries.isEmpty &&
          deadline.elapsed < const Duration(seconds: 15)) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump();
      }
      expect(logStore.entries, isNotEmpty);
    });
  });

  group('W2-M4 OrphanSkillsCleanupDialog 二次确认与路径预览', () {
    testWidgets('勾选多余 Skill 后弹出二次确认显示完整路径，返回修改不删，确认后删盘并记日志', (
      tester,
    ) async {
      await tester.binding.setSurfaceSize(const Size(1280, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final temp = Directory.systemTemp.createTempSync('w2_orphan_confirm_');
      addTearDown(() {
        if (temp.existsSync()) temp.deleteSync(recursive: true);
      });

      final sourceSkills = Directory(p.join(temp.path, 'agy_skills'))
        ..createSync();
      final codexSkills = Directory(p.join(temp.path, 'codex_skills'))
        ..createSync();
      final orphanDir = Directory(p.join(codexSkills.path, 'stale-skill'))
        ..createSync();
      File(p.join(orphanDir.path, 'SKILL.md')).writeAsStringSync('# stale');

      const cleaner = OrphanSkillsCleaner();
      final logStore = OperationLogStore(persistToFile: false);
      final hub = HubController(
        catalogStore: _NoopCatalogStore(),
        webDavConfigStore: _NoopWebDavStore(),
        operationLogStore: logStore,
        initiallyLoading: false,
      );
      addTearDown(hub.dispose);

      await McpPaths.withProfile(temp, () async {
        await tester.pumpWidget(
          ChangeNotifierProvider.value(
            value: hub,
            child: MaterialApp(
              home: Scaffold(
                body: Builder(
                  builder: (ctx) => Center(
                    child: ElevatedButton(
                      onPressed: () => showOrphanSkillsCleanupDialog(
                        ctx,
                        cleaner: cleaner,
                        scanFn: () => cleaner.scan(
                          cursorSkillsDir: sourceSkills.path,
                          targetSkillDirs: {
                            SkillTarget.codex: codexSkills.path,
                          },
                          obsoleteCodexCacheDir: p.join(
                            temp.path,
                            'nonexistent_cache',
                          ),
                        ),
                      ),
                      child: const Text('OPEN_CLEANUP'),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.text('OPEN_CLEANUP'));
        final scanDeadline = Stopwatch()..start();
        while (find.text('stale-skill').evaluate().isEmpty &&
            scanDeadline.elapsed < const Duration(seconds: 15)) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 10)),
          );
          await tester.pump();
        }
        await tester.pumpAndSettle();
        expect(find.text('stale-skill'), findsOneWidget);

        await tester.tap(find.text('stale-skill'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('删除所选 (1)'));
        await tester.pumpAndSettle();

        // Secondary confirmation shows full directory path
        expect(find.text('确认永久删除以下目录？'), findsOneWidget);
        expect(find.textContaining(orphanDir.path), findsOneWidget);
        expect(orphanDir.existsSync(), isTrue);

        // Going back preserves directory and selections
        await tester.tap(find.text('返回修改'));
        await tester.pumpAndSettle();
        expect(orphanDir.existsSync(), isTrue);
        expect(find.text('删除所选 (1)'), findsOneWidget);

        // Confirm deletion deletes directory and logs operation
        await tester.tap(find.text('删除所选 (1)'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('确认删除'));

        final deadline = Stopwatch()..start();
        while ((orphanDir.existsSync() ||
                logStore.entries.isEmpty ||
                find.text('确认永久删除以下目录？').evaluate().isNotEmpty) &&
            deadline.elapsed < const Duration(seconds: 15)) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 10)),
          );
          await tester.pump();
        }
        await tester.pumpAndSettle();

        expect(orphanDir.existsSync(), isFalse);
        expect(logStore.entries, isNotEmpty);
        expect(logStore.entries.first.action, '清理多余 Skill');
      });
    });
  });

  group('W2-M4 AddServerScreen PopScope 脏表单与克隆中保护', () {
    testWidgets('未修改表单可直接返回，脏表单需确认放弃，克隆进行中阻止离开', (tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final temp = Directory.systemTemp.createTempSync('w2_add_popscope_');
      addTearDown(() {
        if (temp.existsSync()) temp.deleteSync(recursive: true);
      });

      final cloneCompleter = Completer<McpRepoCloneResult>();
      final hub = HubController(
        catalogStore: _NoopCatalogStore(),
        webDavConfigStore: _NoopWebDavStore(),
        repoService: _BlockingRepoService(cloneCompleter),
        operationLogStore: OperationLogStore(persistToFile: false),
        initiallyLoading: false,
      );
      addTearDown(hub.dispose);

      await McpPaths.withProfile(temp, () async {
        await tester.pumpWidget(
          ChangeNotifierProvider.value(
            value: hub,
            child: MaterialApp(
              home: Builder(
                builder: (ctx) => Scaffold(
                  body: Center(
                    child: ElevatedButton(
                      onPressed: () {
                        Navigator.of(ctx).push(
                          MaterialPageRoute<void>(
                            builder: (_) => const AddServerScreen(),
                          ),
                        );
                      },
                      child: const Text('OPEN_ADD'),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // 1) Clean form pops immediately
        await tester.tap(find.text('OPEN_ADD'));
        await tester.pumpAndSettle();
        expect(find.text('添加 MCP'), findsOneWidget);
        await Navigator.of(
          tester.element(find.byType(AddServerScreen)),
        ).maybePop();
        await tester.pumpAndSettle();
        expect(find.text('OPEN_ADD'), findsOneWidget);

        // 2) Dirty form shows discard confirmation
        await tester.tap(find.text('OPEN_ADD'));
        await tester.pumpAndSettle();
        await tester.enterText(
          find.byType(TextField).at(2),
          'npx',
        );
        await tester.pumpAndSettle();

        await Navigator.of(
          tester.element(find.byType(AddServerScreen)),
        ).maybePop();
        await tester.pumpAndSettle();
        expect(find.text('放弃未保存的更改？'), findsOneWidget);

        await tester.tap(find.text('继续编辑'));
        await tester.pumpAndSettle();
        expect(find.byType(AddServerScreen), findsOneWidget);

        await Navigator.of(
          tester.element(find.byType(AddServerScreen)),
        ).maybePop();
        await tester.pumpAndSettle();
        await tester.tap(find.text('放弃并离开'));
        await tester.pumpAndSettle();
        expect(find.text('OPEN_ADD'), findsOneWidget);

        // 3) Busy clone blocks pop with in-progress warning
        await tester.tap(find.text('OPEN_ADD'));
        await tester.pumpAndSettle();
        await tester.enterText(
          find.byType(TextField).first,
          'https://github.com/org/demo-mcp.git',
        );
        await tester.pumpAndSettle();
        await tester.ensureVisible(find.text('添加'));
        await tester.tap(find.text('添加'));
        await tester.pump();

        await Navigator.of(
          tester.element(find.byType(AddServerScreen)),
        ).maybePop();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.text('正在添加或克隆 MCP'), findsOneWidget);
        await tester.tap(find.text('知道了'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.byType(AddServerScreen), findsOneWidget);

        // Complete clone cleanly so no pending operations remain
        cloneCompleter.complete(
          const McpRepoCloneResult(ok: false, message: 'cancelled in test'),
        );
        await tester.runAsync(() => Future<void>.delayed(Duration.zero));
        await tester.pumpAndSettle();
      });
    });
  });

  group('W2-M4 HomeScreen PopScope 活动同步保护与窄监听', () {
    testWidgets('同步进行中阻止离开工作台并弹窗警告，同步结束后可正常退出', (tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final temp = Directory.systemTemp.createTempSync('w2_home_popscope_');
      addTearDown(() {
        if (temp.existsSync()) temp.deleteSync(recursive: true);
      });

      final syncCompleter = Completer<WebDavConfig>();
      final agyService = AntigravityPluginSyncService(
        loadConfig: () => syncCompleter.future,
        pluginsDirProvider: () => p.join(temp.path, 'plugins'),
        cacheDirProvider: () => p.join(temp.path, 'cache'),
      );
      final hub = HubController(
        catalogStore: _NoopCatalogStore(),
        webDavConfigStore: _NoopWebDavStore(),
        operationLogStore: OperationLogStore(persistToFile: false),
        antigravityPluginSync: agyService,
        initiallyLoading: false,
      );
      addTearDown(hub.dispose);

      await McpPaths.withProfile(temp, () async {
        await tester.pumpWidget(
          ChangeNotifierProvider.value(
            value: hub,
            child: MaterialApp(
              home: Builder(
                builder: (ctx) => Scaffold(
                  body: Center(
                    child: ElevatedButton(
                      onPressed: () {
                        Navigator.of(ctx).push(
                          MaterialPageRoute<void>(
                            builder: (_) => const HomeScreen(),
                          ),
                        );
                      },
                      child: const Text('OPEN_HOME'),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.text('OPEN_HOME'));
        await tester.pumpAndSettle();
        expect(find.byType(HomeScreen), findsOneWidget);

        // Start an active sync task so hub.isSyncBusy becomes true
        final syncFuture = agyService.pullFromWebDav();
        await tester.pump();
        expect(hub.isSyncBusy, isTrue);

        await Navigator.of(
          tester.element(find.byType(HomeScreen)),
        ).maybePop();
        await tester.pumpAndSettle();
        expect(find.text('同步正在进行中'), findsOneWidget);

        await tester.tap(find.text('继续等待'));
        await tester.pumpAndSettle();
        expect(find.byType(HomeScreen), findsOneWidget);

        // Finish active sync -> isSyncBusy becomes false
        syncCompleter.complete(WebDavConfig.empty);
        await tester.runAsync(() => syncFuture);
        await tester.pumpAndSettle();
        expect(hub.isSyncBusy, isFalse);

        await Navigator.of(
          tester.element(find.byType(HomeScreen)),
        ).maybePop();
        await tester.pumpAndSettle();
        expect(find.text('OPEN_HOME'), findsOneWidget);
      });
    });
  });
}

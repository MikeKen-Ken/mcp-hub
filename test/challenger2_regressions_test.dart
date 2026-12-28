import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mcp_hub/common/app_locale.dart';
import 'package:mcp_hub/common/app_theme.dart';
import 'package:mcp_hub/features/antigravity_plugins/antigravity_plugins.dart';
import 'package:mcp_hub/features/change_diff/change_diff.dart';
import 'package:mcp_hub/features/change_diff/widgets/diff_file_list_pane.dart';
import 'package:mcp_hub/features/change_diff/widgets/diff_viewer_pane.dart';
import 'package:mcp_hub/features/config_backup/config_backup.dart';
import 'package:mcp_hub/features/operation_logs/operation_logs.dart';
import 'package:mcp_hub/features/skill_sync/agent_resource_kind.dart';
import 'package:mcp_hub/features/skill_sync/cursor_hooks_bundle.dart';
import 'package:mcp_hub/features/skill_sync/skill_target.dart';
import 'package:mcp_hub/features/sync_status/cursor_item_counter.dart';
import 'package:mcp_hub/webdav/webdav_config.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

Future<void> _pumpUntilFound(
  WidgetTester tester,
  Finder finder, {
  int maxRounds = 60,
}) async {
  for (var i = 0; i < maxRounds; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 20)),
    );
    await tester.pump();
    if (finder.evaluate().isNotEmpty) return;
  }
}

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await AppLocale.setLanguage(AppLanguage.zh);
  });

  test(
    'ChangeDiffService._collectLiveSnapshot does not drop live files when >50k files trigger LRU eviction',
    timeout: const Timeout(Duration(seconds: 180)),
    () async {
      final temp = await Directory.systemTemp.createTemp('reg2_50k_');
      addTearDown(() async {
        if (await temp.exists()) await temp.delete(recursive: true);
      });

      final agyHome = Directory(p.join(temp.path, 'agy_home'))..createSync();
      final agyConfig = Directory(p.join(agyHome.path, 'config'))..createSync();
      final skillsDir = Directory(p.join(agyConfig.path, 'skills'))
        ..createSync();
      final baselineZip = File(p.join(temp.path, 'snapshots', 'baseline.zip'));

      final payload = Uint8List.fromList([65]);
      for (var d = 0; d < 101; d++) {
        final sub = Directory(p.join(skillsDir.path, 's_$d'))..createSync();
        for (var f = 0; f < 500; f++) {
          File(p.join(sub.path, 'f_$f.txt')).writeAsBytesSync(payload);
        }
      }

      String liveRes(AgentResourceKind r, SkillTarget t) => switch (r) {
        AgentResourceKind.rule => p.join(agyHome.path, 'GEMINI.md'),
        AgentResourceKind.skill => skillsDir.path,
        AgentResourceKind.hook => p.join(agyConfig.path, 'hooks'),
        AgentResourceKind.command => p.join(agyConfig.path, 'commands'),
      };

      final backup = ConfigBackupService(
        resourceSourcesProvider: () => const [],
        codexAgentsMdPathProvider: () => null,
        antigravityPluginsPathProvider: () => null,
        antigravityConfigLayoutProvider: () => null,
        cursorHooksLayoutProvider: () =>
            CursorHooksLayout(configDirectory: agyConfig.path),
      );
      await backup.exportToZip(zipPath: baselineZip.path, servers: const []);

      final diffService = ChangeDiffService(
        loadServers: () async => const [],
        backupService: backup,
        baselineZipPathProvider: () => baselineZip.path,
        liveResourcePathProvider: liveRes,
        cursorHooksLayoutProvider: () =>
            CursorHooksLayout(configDirectory: agyConfig.path),
        codexAgentsMdPathProvider: () => null,
        antigravityPluginsPathProvider: () => null,
        antigravityConfigLayoutProvider: () => null,
      );
      addTearDown(diffService.dispose);

      final scan1 = await diffService.computeUncommittedDiff();
      expect(scan1.items.length, 50500);

      final scan2 = await diffService.computeUncommittedDiff();
      expect(
        scan2.items.length,
        50500,
        reason: 'Warm scan above 50k cache cap must not drop evicted live files',
      );
    },
  );

  test(
    'CursorItemCounter.countNonDotFiles prunes node_modules and build directories',
    () async {
      final temp = await Directory.systemTemp.createTemp('reg2_counter_');
      addTearDown(() async {
        if (await temp.exists()) await temp.delete(recursive: true);
      });

      final hooksDir = Directory(p.join(temp.path, 'hooks'))..createSync();
      File(p.join(hooksDir.path, 'pre_tool.js')).writeAsStringSync('// hook');
      final nmDir = Directory(p.join(hooksDir.path, 'my_hook', 'node_modules', 'pkg'))
        ..createSync(recursive: true);
      for (var i = 0; i < 50; i++) {
        File(p.join(nmDir.path, 'dep_$i.js')).writeAsStringSync('x');
      }
      final buildDir = Directory(p.join(hooksDir.path, 'build'))..createSync();
      for (var i = 0; i < 20; i++) {
        File(p.join(buildDir.path, 'out_$i.js')).writeAsStringSync('y');
      }

      expect(CursorItemCounter.countNonDotFiles(hooksDir.path), 1);
    },
  );

  testWidgets(
    'ChangeDiffScreen does not hijack j/k/n/p or Ctrl+F arrow keys while search TextFields are focused',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 820));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      late Directory tempRoot;
      late ChangeDiffService diffService;

      await tester.runAsync(() async {
        tempRoot = await Directory.systemTemp.createTemp('reg2_diff_kbd_');
        final agyHome = await Directory(
          p.join(tempRoot.path, 'agy_home'),
        ).create(recursive: true);
        final agyConfig = await Directory(
          p.join(agyHome.path, 'config'),
        ).create(recursive: true);
        final baselineZip = File(
          p.join(tempRoot.path, 'snapshots', 'baseline.zip'),
        );

        String liveRes(AgentResourceKind r, SkillTarget t) => switch (r) {
          AgentResourceKind.rule => p.join(agyHome.path, 'GEMINI.md'),
          AgentResourceKind.skill => p.join(agyConfig.path, 'skills'),
          AgentResourceKind.hook => p.join(agyConfig.path, 'hooks'),
          AgentResourceKind.command => p.join(agyConfig.path, 'commands'),
        };

        final skillFile = File(
          p.join(
            liveRes(AgentResourceKind.skill, SkillTarget.antigravity),
            'alpha-skill',
            'SKILL.md',
          ),
        );
        await skillFile.parent.create(recursive: true);
        final initialLines = [
          for (var i = 1; i <= 40; i++) 'line $i content',
        ];
        await skillFile.writeAsString('${initialLines.join('\n')}\n');

        final geminiFile = File(
          liveRes(AgentResourceKind.rule, SkillTarget.antigravity),
        );
        await geminiFile.writeAsString('rule one\n');

        final backupService = ConfigBackupService(
          resourceSourcesProvider: () sync* {
            for (final r in [
              AgentResourceKind.skill,
              AgentResourceKind.rule,
            ]) {
              yield ConfigBackupResourceSource(
                sourcePath: liveRes(r, SkillTarget.antigravity),
                zipPath: ConfigBackupPaths.resourceZipDir(
                  r,
                  SkillTarget.antigravity,
                ),
              );
            }
          },
          codexAgentsMdPathProvider: () => null,
          antigravityPluginsPathProvider: () => null,
          antigravityConfigLayoutProvider: () => null,
          cursorHooksLayoutProvider: () =>
              CursorHooksLayout(configDirectory: agyConfig.path),
        );

        diffService = ChangeDiffService(
          loadServers: () async => const [],
          backupService: backupService,
          baselineZipPathProvider: () => baselineZip.path,
          liveResourcePathProvider: liveRes,
          cursorHooksLayoutProvider: () =>
              CursorHooksLayout(configDirectory: agyConfig.path),
          codexAgentsMdPathProvider: () => null,
          antigravityPluginsPathProvider: () => null,
          antigravityConfigLayoutProvider: () => null,
        );

        await diffService.captureSyncBaseline();
        final editedLines = List<String>.from(initialLines);
        editedLines[1] = 'line 2 NEEDLE alpha';
        editedLines[35] = 'line 36 NEEDLE beta';
        await skillFile.writeAsString('${editedLines.join('\n')}\n');
        await geminiFile.writeAsString('rule two updated\n');
      });

      addTearDown(() {
        diffService.dispose();
        if (tempRoot.existsSync()) tempRoot.deleteSync(recursive: true);
      });

      final viewerController = DiffViewerController();
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.light(),
          home: Scaffold(
            body: ChangeDiffScreen(
              serviceOverride: diffService,
              viewerController: viewerController,
            ),
          ),
        ),
      );

      await _pumpUntilFound(tester, find.text('alpha-skill/SKILL.md'));
      await _pumpUntilFound(tester, find.textContaining('NEEDLE alpha'));

      // 1. DiffFileListPane search field focused
      final fileSearchField = find.descendant(
        of: find.byType(DiffFileListPane),
        matching: find.byType(TextField),
      );
      await tester.tap(fileSearchField);
      await tester.pump();

      expect(
        await tester.sendKeyEvent(LogicalKeyboardKey.keyJ),
        isFalse,
        reason: 'keyJ must not be hijacked when file search field is focused',
      );
      expect(
        await tester.sendKeyEvent(LogicalKeyboardKey.keyK),
        isFalse,
        reason: 'keyK must not be hijacked when file search field is focused',
      );
      expect(
        await tester.sendKeyEvent(LogicalKeyboardKey.keyN),
        isFalse,
        reason: 'keyN must not be hijacked when file search field is focused',
      );
      expect(
        await tester.sendKeyEvent(LogicalKeyboardKey.keyP),
        isFalse,
        reason: 'keyP must not be hijacked when file search field is focused',
      );
      expect(viewerController.activeHunkIndex, -1);

      // 2. Ctrl+F DiffViewerPane search field focused
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.keyF);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.keyF);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump(const Duration(milliseconds: 100));

      expect(viewerController.searchOpen, isTrue);
      final inDiffSearchField = find.descendant(
        of: find.byType(DiffViewerPane),
        matching: find.byType(TextField),
      );
      await tester.tap(inDiffSearchField);
      await tester.pump();

      expect(
        await tester.sendKeyEvent(LogicalKeyboardKey.keyJ),
        isFalse,
        reason: 'keyJ must not be hijacked when Ctrl+F search field is focused',
      );
      expect(
        await tester.sendKeyEvent(LogicalKeyboardKey.keyN),
        isFalse,
        reason: 'keyN must not be hijacked when Ctrl+F search field is focused',
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pump();
      expect(
        find.textContaining('NEEDLE alpha'),
        findsOneWidget,
        reason:
            'arrowDown must not switch files when Ctrl+F search field is focused',
      );
      expect(find.text('rule two updated'), findsNothing);
    },
  );

  test(
    'AntigravityPluginSyncService progress label contains zero Chinese in English mode',
    () async {
      await AppLocale.setLanguage(AppLanguage.en);
      final temp = await Directory.systemTemp.createTemp('reg2_en_agy_');
      addTearDown(() async {
        if (await temp.exists()) await temp.delete(recursive: true);
      });

      final labels = <String>[];
      final svc = AntigravityPluginSyncService(
        loadConfig: () async => WebDavConfig.empty,
        pluginsDirProvider: () => temp.path,
        cacheDirProvider: () => temp.path,
      );
      svc.addListener(() {
        final label = svc.progress?.label;
        if (label != null) labels.add(label);
      });
      addTearDown(svc.dispose);

      await svc.pushToWebDav();
      final cjk = RegExp(r'[\u4e00-\u9fff]');
      for (final label in labels) {
        expect(
          cjk.hasMatch(label),
          isFalse,
          reason: 'English-mode progress label leaked Chinese: "$label"',
        );
      }
    },
  );

  test('OperationLogStore does not notifyListeners after dispose()', () async {
    final loadGate = Completer<void>();
    final store = OperationLogStore(
      persistToFile: false,
      prefsLoader: () async {
        await loadGate.future;
        return SharedPreferences.getInstance();
      },
    );
    final loadFuture = store.load();
    store.dispose();
    loadGate.complete();
    await loadFuture;

    await expectLater(
      store.append(
        OperationLogEntry(
          id: 'after-dispose-1',
          timestamp: DateTime.now(),
          category: OperationLogCategory.sync,
          status: OperationLogStatus.success,
          action: 'test',
          summary: 'after dispose',
          detail: '',
        ),
      ),
      completes,
    );
  });
}

import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mcp_hub/common/app_theme.dart';
import 'package:mcp_hub/features/change_diff/change_diff.dart';
import 'package:mcp_hub/features/change_diff/widgets/diff_viewer_pane.dart';
import 'package:mcp_hub/features/config_backup/config_backup.dart';
import 'package:mcp_hub/features/skill_sync/agent_resource_kind.dart';
import 'package:mcp_hub/features/skill_sync/cursor_hooks_bundle.dart';
import 'package:mcp_hub/features/skill_sync/skill_target.dart';
import 'package:mcp_hub/models/mcp_server_entry.dart';
import 'package:mcp_hub/models/mcp_transport.dart';
import 'package:path/path.dart' as p;

Future<void> _capture(WidgetTester tester, GlobalKey key, String name) async {
  await tester.runAsync(() async {
    final boundary =
        key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
    final image = await boundary.toImage(pixelRatio: 1);
    final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
    final file = File('build/visual_qa/$name.png');
    await file.parent.create(recursive: true);
    await file.writeAsBytes(bytes!.buffer.asUint8List());
  });
}

Future<void> _pumpUntilFound(
  WidgetTester tester,
  Finder finder, {
  int maxRounds = 40,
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
  testWidgets('ChangeDiffScreen renders unified and split diff views cleanly', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1240, 820);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    late Directory tempRoot;
    late ChangeDiffService diffService;

    await tester.runAsync(() async {
      tempRoot = await Directory.systemTemp.createTemp('change_diff_ui_');
      final agyHome = await Directory(
        p.join(tempRoot.path, 'agy_home'),
      ).create(recursive: true);
      final agyConfig = await Directory(
        p.join(agyHome.path, 'config'),
      ).create(recursive: true);
      final baselineZip = File(
        p.join(tempRoot.path, 'snapshots', 'last_sync_baseline.zip'),
      );
      var servers = [
        const McpServerEntry(
          id: 'context7',
          name: 'Context7',
          transport: McpTransport.stdio,
          command: 'npx',
          args: ['-y', '@upstash/context7-mcp'],
          env: {'API_KEY': 'sk-secret-demo'},
        ),
      ];

      String liveRes(AgentResourceKind r, SkillTarget t) => switch (r) {
        AgentResourceKind.rule => p.join(agyHome.path, 'GEMINI.md'),
        AgentResourceKind.skill => p.join(agyConfig.path, 'skills'),
        AgentResourceKind.hook => p.join(agyConfig.path, 'hooks'),
        AgentResourceKind.command => p.join(agyConfig.path, 'commands'),
      };

      final skillFile = File(
        p.join(
          liveRes(AgentResourceKind.skill, SkillTarget.antigravity),
          'my-skill',
          'SKILL.md',
        ),
      );
      await skillFile.parent.create(recursive: true);
      await skillFile.writeAsString(
        '# My Skill\n\n## Overview\nOriginal instruction line.\nKeep this context.\n',
      );

      final oldHook = File(p.join(agyConfig.path, 'hooks.json'));
      await oldHook.writeAsString('{"hooks":["legacy"]}\n');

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
        loadServers: () async => servers,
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

      const longUpdatedLine =
          'Updated instruction line with extra guidance: 请确保所有长段落、配置文件路径 C:\\Users\\Example\\Projects\\mcp-hub\\docs\\very-long-specification-segment\\README.md 与参考链接 https://example.com/docs/v2/change-diff/word-wrap-verification-details 在统一与双栏对比视图中都能自动换行阅读。';
      await skillFile.writeAsString(
        '# My Skill\n\n## Overview\n$longUpdatedLine\nAdded new check step.\nKeep this context.\n',
      );
      final geminiMd = File(
        liveRes(AgentResourceKind.rule, SkillTarget.antigravity),
      );
      await geminiMd.writeAsString('Always run flutter analyze.\n');
      await oldHook.delete();
      servers = [
        servers.first.copyWith(args: ['-y', '@upstash/context7-mcp@latest']),
      ];
    });

    addTearDown(() async {
      diffService.dispose();
      await tester.runAsync(() async {
        if (await tempRoot.exists()) {
          await tempRoot.delete(recursive: true);
        }
      });
    });

    final key = GlobalKey();
    await tester.pumpWidget(
      RepaintBoundary(
        key: key,
        child: MaterialApp(
          theme: AppTheme.light(),
          home: Scaffold(
            body: ChangeDiffScreen(serviceOverride: diffService),
          ),
        ),
      ),
    );

    await _pumpUntilFound(tester, find.text('my-skill/SKILL.md'));
    expect(find.text('my-skill/SKILL.md'), findsWidgets);
    expect(find.text('GEMINI.md'), findsOneWidget);
    expect(find.text('hooks.json'), findsOneWidget);

    await tester.tap(find.text('my-skill/SKILL.md').first);
    await _pumpUntilFound(
      tester,
      find.textContaining('Updated instruction line'),
    );

    // Word wrap is enabled by default and wraps long lines cleanly.
    final wrapChipFinder = find.widgetWithText(FilterChip, '自动换行');
    expect(wrapChipFinder, findsOneWidget);
    expect(tester.widget<FilterChip>(wrapChipFinder).selected, isTrue);

    final viewerScrollFinder = find.descendant(
      of: find.byType(DiffViewerPane),
      matching: find.byType(SingleChildScrollView),
    );
    final longLineFinder = find.textContaining('Updated instruction line');
    expect(tester.widget<Text>(longLineFinder).softWrap, isTrue);
    expect(tester.getSize(longLineFinder).height, greaterThan(26));
    expect(viewerScrollFinder, findsNothing);
    await _capture(tester, key, 'change_diff_unified_wrap');

    // Split layout also wraps long lines vertically.
    await tester.tap(find.text('双栏'));
    await tester.pump();
    expect(tester.widget<Text>(longLineFinder).softWrap, isTrue);
    expect(tester.getSize(longLineFinder).height, greaterThan(26));
    expect(viewerScrollFinder, findsNothing);
    await _capture(tester, key, 'change_diff_split_wrap');

    // Turning off word wrap restores single-line horizontal scrolling in both layouts.
    await tester.tap(wrapChipFinder);
    await tester.pump();
    expect(tester.widget<FilterChip>(wrapChipFinder).selected, isFalse);
    expect(tester.widget<Text>(longLineFinder).softWrap, isFalse);
    expect(tester.getSize(longLineFinder).height, lessThanOrEqualTo(24));
    expect(viewerScrollFinder, findsOneWidget);
    await _capture(tester, key, 'change_diff_split_nowrap');

    await tester.tap(find.text('统一'));
    await tester.pump();
    expect(tester.widget<Text>(longLineFinder).softWrap, isFalse);
    expect(tester.getSize(longLineFinder).height, lessThanOrEqualTo(24));
    expect(viewerScrollFinder, findsOneWidget);
    await _capture(tester, key, 'change_diff_unified_nowrap');

    // Re-enable word wrap and switch back to Split before continuing checks.
    await tester.tap(wrapChipFinder);
    await tester.pump();
    await tester.tap(find.text('双栏'));
    await tester.pump();

    // Toggle full file cleanly.
    await tester.tap(find.widgetWithText(FilterChip, '仅改动'));
    await tester.pump();
    expect(find.text('全文'), findsOneWidget);

    // Select catalog.json and verify secret masking hides & reveals secret when toggled.
    await tester.tap(find.text('catalog.json').first);
    await _pumpUntilFound(tester, find.textContaining('••••••••'));
    expect(find.textContaining('sk-secret-demo'), findsNothing);

    await tester.tap(find.widgetWithText(FilterChip, '脱敏'));
    await _pumpUntilFound(tester, find.textContaining('sk-secret-demo'));

    // Search filter + clear button.
    await tester.enterText(find.byType(TextField), 'GEMINI');
    await tester.pump();
    expect(find.text('GEMINI.md'), findsOneWidget);
    expect(find.text('hooks.json'), findsNothing);

    await tester.tap(find.byIcon(Icons.close));
    await tester.pump();
    expect(find.text('hooks.json'), findsOneWidget);

    // Resize across 820px split threshold & narrow screen (<820px) without overflow.
    tester.view.physicalSize = const Size(820, 720);
    await tester.pump();
    expect(tester.takeException(), isNull);

    tester.view.physicalSize = const Size(740, 700);
    await tester.pump();
    expect(tester.takeException(), isNull);
  });
}

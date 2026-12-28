import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mcp_hub/app.dart';
import 'package:mcp_hub/common/app_locale.dart';
import 'package:mcp_hub/common/app_theme.dart';
import 'package:mcp_hub/common/resilient_file_ops.dart';
import 'package:mcp_hub/common/sync_progress.dart';
import 'package:mcp_hub/controllers/hub_controller.dart';
import 'package:mcp_hub/features/change_diff/change_diff.dart';
import 'package:mcp_hub/features/change_diff/widgets/diff_viewer_pane.dart';
import 'package:mcp_hub/features/config_backup/config_backup.dart';
import 'package:mcp_hub/features/operation_logs/operation_logs.dart';
import 'package:mcp_hub/features/skill_sync/agent_resource_kind.dart';
import 'package:mcp_hub/features/skill_sync/cursor_hooks_bundle.dart';
import 'package:mcp_hub/features/skill_sync/skill_target.dart';
import 'package:mcp_hub/models/mcp_server_entry.dart';
import 'package:mcp_hub/models/mcp_transport.dart';
import 'package:mcp_hub/services/hub_mcp_constants.dart';
import 'package:mcp_hub/services/mcp_catalog_store.dart';
import 'package:mcp_hub/services/mcp_paths_io.dart';
import 'package:mcp_hub/webdav/webdav_config.dart';
import 'package:mcp_hub/webdav/zip_directory_codec.dart';
import 'package:mcp_hub/webdav/zip_package_meta.dart';
import 'package:mcp_hub/widgets/command_palette_dialog.dart';
import 'package:mcp_hub/widgets/op_status/op_status_bar.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakeCatalogStore extends McpCatalogStore {
  _FakeCatalogStore(this.initial);

  final List<McpServerEntry> initial;

  @override
  Future<List<McpServerEntry>> load() async => initial;

  @override
  Future<void> save(List<McpServerEntry> servers) async {}
}

class _NoopWebDavStore extends WebDavConfigStore {
  @override
  Future<WebDavConfig> load() async => WebDavConfig.empty;

  @override
  Future<void> save(WebDavConfig config) async {}
}

class _StubChangeDiffService extends ChangeDiffService {
  _StubChangeDiffService() : super(loadServers: () async => const []);

  @override
  int get uncommittedChangeCount => 0;

  @override
  Future<DiffSummary> computeUncommittedDiff({bool silent = false}) async =>
      DiffSummary(
        mode: DiffCompareMode.uncommitted,
        beforeLabel: 'Last Sync',
        afterLabel: 'Local',
        computedAt: DateTime(2026, 12, 27),
        hasBaseline: true,
        items: const [],
      );
}

Future<void> _pumpUntilFound(
  WidgetTester tester,
  Finder finder, {
  int maxRounds = 50,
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
    PackageInfo.setMockInitialValues(
      appName: 'Agent Hub',
      packageName: 'com.mikeken.mcphub',
      version: '0.1.76',
      buildNumber: '1',
      buildSignature: '',
    );
  });

  group('CommandPaletteDialog & Ctrl+K / Cmd+K', () {
    testWidgets(
      'Ctrl+K opens palette, filters commands, switches tabs and jumps to MCP server',
      timeout: const Timeout(Duration(seconds: 20)),
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(1280, 860));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final temp = Directory.systemTemp.createTempSync('w4_cmd_palette_');
        addTearDown(() async {
          if (await temp.exists()) {
            await ResilientFileOps.deleteEntityResilient(temp);
          }
        });

        await McpPaths.withProfile(temp, () async {
          final hub = HubController(
            catalogStore: _FakeCatalogStore([
              const McpServerEntry(
                id: HubMcpConstants.serverKey,
                name: 'Agent Hub',
                transport: McpTransport.http,
                enabled: false,
                builtIn: true,
              ),
              const McpServerEntry(
                id: 'playwright-mcp',
                name: 'Playwright MCP',
                transport: McpTransport.http,
                url: 'https://example.com/mcp',
                enabled: false,
              ),
            ]),
            webDavConfigStore: _NoopWebDavStore(),
            changeDiffService: _StubChangeDiffService(),
            initiallyLoading: false,
            operationLogStore: OperationLogStore(persistToFile: false),
          );
          addTearDown(hub.dispose);

          await tester.runAsync(hub.load);

          await tester.pumpWidget(
            ChangeNotifierProvider.value(
              value: hub,
              child: const McpHubApp(),
            ),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 250));

          // 1. Ctrl+K opens CommandPaletteDialog
          await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
          await tester.sendKeyDownEvent(LogicalKeyboardKey.keyK);
          await tester.sendKeyUpEvent(LogicalKeyboardKey.keyK);
          await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 250));

          expect(find.byType(CommandPaletteDialog), findsOneWidget);

          // 2. Filter to Operation Logs tab and execute via Enter
          await tester.enterText(
            find.descendant(
              of: find.byType(CommandPaletteDialog),
              matching: find.byType(TextField),
            ),
            '操作日志',
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 250));

          await tester.sendKeyEvent(LogicalKeyboardKey.enter);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 250));

          expect(find.byType(CommandPaletteDialog), findsNothing);
          expect(find.text('全部类型'), findsOneWidget);

          // 3. Cmd+K (meta: true) opens CommandPaletteDialog, Escape closes it
          await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
          await tester.sendKeyDownEvent(LogicalKeyboardKey.keyK);
          await tester.sendKeyUpEvent(LogicalKeyboardKey.keyK);
          await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 250));

          expect(find.byType(CommandPaletteDialog), findsOneWidget);
          await tester.sendKeyEvent(LogicalKeyboardKey.escape);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 250));
          expect(find.byType(CommandPaletteDialog), findsNothing);

          // 4. Ctrl+K, filter for Playwright MCP, ArrowDown/ArrowUp & Enter jumps to MCP Servers tab
          await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
          await tester.sendKeyDownEvent(LogicalKeyboardKey.keyK);
          await tester.sendKeyUpEvent(LogicalKeyboardKey.keyK);
          await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 250));

          await tester.enterText(
            find.descendant(
              of: find.byType(CommandPaletteDialog),
              matching: find.byType(TextField),
            ),
            'playwright-mcp',
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 250));

          // Verify ArrowDown / ArrowUp keep valid selection without error
          await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
          await tester.pump();
          await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
          await tester.pump();
          await tester.sendKeyEvent(LogicalKeyboardKey.enter);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 250));

          expect(find.byType(CommandPaletteDialog), findsNothing);
          expect(find.text('Playwright MCP'), findsWidgets);
        });
      },
    );
  });

  group('ChangeDiffScreen Keyboard Navigation & In-Diff Search', () {
    testWidgets('supports ArrowDown/ArrowUp/j/k file switch, n/p/F7 hunk jump, and Ctrl+F in-diff search', (
      tester,
    ) async {
      await tester.binding.setSurfaceSize(const Size(1280, 820));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      late Directory tempRoot;
      late ChangeDiffService diffService;

      await tester.runAsync(() async {
        tempRoot = await Directory.systemTemp.createTemp('w4_diff_kbd_');
        final agyHome = await Directory(
          p.join(tempRoot.path, 'agy_home'),
        ).create(recursive: true);
        final agyConfig = await Directory(
          p.join(agyHome.path, 'config'),
        ).create(recursive: true);
        final baselineZip = File(
          p.join(tempRoot.path, 'snapshots', 'last_sync_baseline.zip'),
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
        if (tempRoot.existsSync()) {
          tempRoot.deleteSync(recursive: true);
        }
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

      expect(viewerController.hunkCount, 2);

      // Jump hunks via 'n', 'p', F7, Shift+F7
      await tester.sendKeyEvent(LogicalKeyboardKey.keyN);
      await tester.pump();
      expect(viewerController.activeHunkIndex, 0);

      await tester.sendKeyEvent(LogicalKeyboardKey.f7);
      await tester.pump();
      expect(viewerController.activeHunkIndex, 1);

      await tester.sendKeyEvent(LogicalKeyboardKey.keyP);
      await tester.pump();
      expect(viewerController.activeHunkIndex, 0);

      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.f7);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.pump();
      expect(viewerController.activeHunkIndex, 1);

      // Ctrl+F opens and focuses in-diff search bar, highlights & steps matches
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.keyF);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.keyF);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pumpAndSettle();

      expect(viewerController.searchOpen, isTrue);
      expect(find.byType(TextField), findsNWidgets(2));

      final inDiffSearchField = find.descendant(
        of: find.byType(DiffViewerPane),
        matching: find.byType(TextField),
      );
      await tester.enterText(inDiffSearchField, 'NEEDLE');
      await tester.pumpAndSettle();

      expect(viewerController.matchCount, 2);
      expect(viewerController.activeMatchIndex, 0);
      expect(find.text('1 / 2'), findsOneWidget);

      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      expect(viewerController.activeMatchIndex, 1);
      expect(find.text('2 / 2'), findsOneWidget);

      // Escape closes search bar cleanly
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(viewerController.searchOpen, isFalse);

      // ArrowDown / ArrowUp / j / k switch between filtered files
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await _pumpUntilFound(tester, find.text('rule two updated'));
      expect(find.text('rule two updated'), findsOneWidget);

      await tester.sendKeyEvent(LogicalKeyboardKey.keyK);
      await _pumpUntilFound(tester, find.textContaining('NEEDLE alpha'));
      expect(find.textContaining('NEEDLE alpha'), findsOneWidget);

      await tester.sendKeyEvent(LogicalKeyboardKey.keyJ);
      await _pumpUntilFound(tester, find.text('rule two updated'));
      expect(find.text('rule two updated'), findsOneWidget);

      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await _pumpUntilFound(tester, find.textContaining('NEEDLE alpha'));
      expect(find.textContaining('NEEDLE alpha'), findsOneWidget);
    });
  });

  group('OpStatusBar Cancellation', () {
    testWidgets('Cancel button triggers SyncCancellationToken.cancel() and updates UI', (
      tester,
    ) async {
      final token = SyncCancellationToken();
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.light(),
          home: Scaffold(
            body: OpStatusBar(
              progress: SyncProgress(
                label: '正在同步',
                current: 1,
                total: 4,
                cancellationToken: token,
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      expect(token.isCancelled, isFalse);
      expect(find.text('取消'), findsOneWidget);

      await tester.tap(find.text('取消'));
      await tester.pump();

      expect(token.isCancelled, isTrue);
      expect(find.text('正在取消…'), findsWidgets);
    });
  });

  group('LineDiffEngine Myers trace slice & equivalence', () {
    test('sliced Myers trace cuts memory >= 75% and produces exact line-for-line diff', () {
      final a = [for (var i = 0; i < 600; i++) 'line_$i'];
      final b = List<String>.from(a);
      b[12] = 'line_12_edited';
      b[120] = 'line_120_edited';
      b.insert(250, 'inserted_250');
      b.removeAt(400);
      b[520] = 'line_520_edited';

      final res = LineDiffEngine.diff(
        a.join('\n'),
        b.join('\n'),
        maxEditDistance: 2000,
      );
      expect(res.truncated, isFalse);
      expect(res.addedLines, 4);
      expect(res.removedLines, 4);

      // Reconstruct old and new texts from allLines to prove 100% equivalence.
      final reconstructedOld = [
        for (final line in res.allLines)
          if (line.kind != DiffLineKind.added) line.text,
      ];
      final reconstructedNew = [
        for (final line in res.allLines)
          if (line.kind != DiffLineKind.removed) line.text,
      ];
      expect(reconstructedOld, a);
      expect(reconstructedNew, b);

      // Check Myers trace memory reduction on middle window.
      final midA = a.sublist(12, 521);
      final midB = b.sublist(12, 521);
      final slicedInts = LineDiffEngine.measureMyersTraceIntsForTest(
        midA,
        midB,
        maxEditDistance: 2000,
      );
      // Actual edit distance D = 8 (9 trace rows: d = 0..8), maxD = 1018
      // Legacy trace ints = 9 * (2 * 1018 + 1) = 18333; sliced = sum(2d+1, d=0..8) = 81.
      const legacyInts = 9 * (2 * 1018 + 1);
      expect(slicedInts, lessThan((legacyInts * 0.25).floor()));
      expect(slicedInts, 81);
    });
  });

  group('ZipDirectoryCodec streaming & atomic merge', () {
    test('streaming packDirectory, readPackageMeta, extractTo, atomic merge, and computeDirectoryHash', () async {
      final temp = await Directory.systemTemp.createTemp('w4_zip_stream_');
      addTearDown(() async {
        if (await temp.exists()) await temp.delete(recursive: true);
      });

      final src = Directory(p.join(temp.path, 'src'))..createSync();
      File(p.join(src.path, 'small.txt')).writeAsStringSync('hello');
      File(p.join(src.path, 'empty.txt')).writeAsBytesSync(const []);
      // > 256 KB binary payload (exceeds 64 KB stream chunk size)
      final largePayload = Uint8List.fromList(
        List<int>.generate(300 * 1024, (i) => (i * 31) & 0xff),
      );
      File(p.join(src.path, 'nested', 'large.bin'))
        ..createSync(recursive: true)
        ..writeAsBytesSync(largePayload);

      const codec = ZipDirectoryCodec();
      final entries = await codec.collectDirectoryEntries(sourceDir: src.path);
      final expectedHash = await codec.computeEntriesHash(entries);
      final dirHash = await codec.computeDirectoryHash(sourceDir: src.path);
      expect(dirHash, expectedHash);

      final zipPath = p.join(temp.path, 'packed.zip');
      final uploadedAt = DateTime.utc(2026, 12, 27, 12, 0);
      final meta = ZipPackageMeta(uploadedAt: uploadedAt);
      await codec.packDirectory(
        sourceDir: src.path,
        zipPath: zipPath,
        extraEntries: {ZipPackageMeta.entryName: meta.toUtf8Json()},
      );

      final readMeta = await codec.readPackageMeta(zipPath);
      expect(readMeta?.uploadedAt.toUtc(), uploadedAt);

      final extractDest = Directory(p.join(temp.path, 'extract_to'));
      final count = await codec.extractTo(
        zipPath: zipPath,
        targetDir: extractDest.path,
        wipeTarget: true,
      );
      expect(count, 3);
      expect(
        File(p.join(extractDest.path, 'nested', 'large.bin')).readAsBytesSync(),
        largePayload,
      );

      // Merge mode (wipeTarget: false) atomically overwrites existing file and keeps unrelated file.
      final mergeDest = Directory(p.join(temp.path, 'merge_dest'))..createSync();
      File(p.join(mergeDest.path, 'small.txt')).writeAsStringSync('stale');
      File(p.join(mergeDest.path, 'extra.txt')).writeAsStringSync('keep');

      final zipBytes = await File(zipPath).readAsBytes();
      final mergeRes = await codec.extractBytesWithMeta(
        zipBytes: zipBytes,
        targetDir: mergeDest.path,
        wipeTarget: false,
        computeDirHash: true,
      );
      expect(mergeRes.fileCount, 3);
      expect(mergeRes.dirHash, expectedHash);
      expect(
        File(p.join(mergeDest.path, 'small.txt')).readAsStringSync(),
        'hello',
      );
      expect(
        File(p.join(mergeDest.path, 'extra.txt')).readAsStringSync(),
        'keep',
      );
    });
  });
}

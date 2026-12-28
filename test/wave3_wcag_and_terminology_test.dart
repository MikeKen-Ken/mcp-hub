import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mcp_hub/app.dart';
import 'package:mcp_hub/common/app_locale.dart';
import 'package:mcp_hub/common/app_theme.dart';
import 'package:mcp_hub/controllers/hub_controller.dart';
import 'package:mcp_hub/features/app_update/app_update_screen.dart';
import 'package:mcp_hub/features/app_update/app_update_service.dart';
import 'package:mcp_hub/features/app_update/github_release_models.dart';
import 'package:mcp_hub/features/change_diff/change_diff.dart';
import 'package:mcp_hub/features/config_backup/config_backup.dart';
import 'package:mcp_hub/features/hub_configuration/widgets/sync_hub_view.dart';
import 'package:mcp_hub/features/local_mcp/mcp_workbench_view.dart';
import 'package:mcp_hub/features/operation_logs/operation_logs.dart';
import 'package:mcp_hub/features/skill_sync/agent_resource_kind.dart';
import 'package:mcp_hub/features/skill_sync/cursor_hooks_bundle.dart';
import 'package:mcp_hub/features/skill_sync/skill_target.dart';
import 'package:mcp_hub/models/mcp_server_entry.dart';
import 'package:mcp_hub/models/mcp_transport.dart';
import 'package:mcp_hub/screens/settings_hub_view.dart';
import 'package:mcp_hub/screens/webdav_settings_screen.dart';
import 'package:mcp_hub/services/hub_mcp_constants.dart';
import 'package:mcp_hub/services/mcp_catalog_store.dart';
import 'package:mcp_hub/services/mcp_paths_io.dart';
import 'package:mcp_hub/webdav/webdav_config.dart';
import 'package:mcp_hub/widgets/app_sidebar.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

double _linearizeSrgb(double channel) {
  return channel <= 0.04045
      ? channel / 12.92
      : math.pow((channel + 0.055) / 1.055, 2.4).toDouble();
}

double _relativeLuminance(Color color) {
  final r = _linearizeSrgb(color.r);
  final g = _linearizeSrgb(color.g);
  final b = _linearizeSrgb(color.b);
  return 0.2126 * r + 0.7152 * g + 0.0722 * b;
}

double _contrastRatio(Color foreground, Color background) {
  final effectiveBg = background.a < 1.0
      ? Color.alphaBlend(background, const Color(0xFFFFFFFF))
      : background;
  final effectiveFg = foreground.a < 1.0
      ? Color.alphaBlend(foreground, effectiveBg)
      : foreground;
  final l1 = _relativeLuminance(effectiveFg);
  final l2 = _relativeLuminance(effectiveBg);
  final lighter = math.max(l1, l2);
  final darker = math.min(l1, l2);
  return (lighter + 0.05) / (darker + 0.05);
}

void _expectContrastAtLeast(
  String pairName,
  Color fg,
  Color bg,
  double minRatio,
) {
  final ratio = _contrastRatio(fg, bg);
  expect(
    ratio,
    greaterThanOrEqualTo(minRatio),
    reason:
        '$pairName contrast ${ratio.toStringAsFixed(2)}:1 is below $minRatio:1',
  );
}

class _NoopCatalogStore extends McpCatalogStore {
  _NoopCatalogStore([this.initial = const []]);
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
  _StubChangeDiffService({required this.stubPendingCount})
    : super(loadServers: () async => const []);

  final int stubPendingCount;

  @override
  int get uncommittedChangeCount => stubPendingCount;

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

  @override
  Future<DiffSummary> computePendingApplyDiff() async => DiffSummary(
    mode: DiffCompareMode.pendingApply,
    beforeLabel: 'Live',
    afterLabel: 'Cache',
    computedAt: DateTime(2026, 12, 27),
    hasBaseline: true,
    items: const [],
  );
}

class _StubAppUpdateService extends AppUpdateService {
  _StubAppUpdateService()
    : super(
        isWindowsOverride: true,
        isAndroidOverride: false,
        packageInfoLoader: () async => PackageInfo(
          appName: 'Agent Hub',
          packageName: 'com.mikeken.mcphub',
          version: '0.1.76',
          buildNumber: '1',
        ),
      );

  @override
  Future<AppUpdateCheckResult> checkForUpdate() async {
    return AppUpdateCheckResult(
      currentVersion: '0.1.76',
      currentBuild: '1',
      release: GithubReleaseInfo(
        tagName: 'v0.1.77',
        name: 'v0.1.77',
        body: 'Bug fixes and performance improvements.',
        htmlUrl: 'https://github.com/MikeKen-Ken/mcp-hub/releases/tag/v0.1.77',
        draft: false,
        prerelease: false,
        publishedAt: DateTime.utc(2026, 12, 1),
        assets: const [
          GithubReleaseAsset(
            name: 'McpHub-0.1.77-windows-x86-64.zip',
            browserDownloadUrl:
                'https://github.com/MikeKen-Ken/mcp-hub/releases/download/v0.1.77/McpHub-0.1.77-windows-x86-64.zip',
            size: 1024,
            updatedAt: null,
          ),
        ],
      ),
      asset: const GithubReleaseAsset(
        name: 'McpHub-0.1.77-windows-x86-64.zip',
        browserDownloadUrl:
            'https://github.com/MikeKen-Ken/mcp-hub/releases/download/v0.1.77/McpHub-0.1.77-windows-x86-64.zip',
        size: 1024,
        updatedAt: null,
      ),
      updateAvailable: true,
      message: 'New version 0.1.77 found',
    );
  }
}

void _assertZeroChineseRendered(
  WidgetTester tester,
  String viewName, {
  Set<String> allowedExact = const {},
}) {
  final cjkPattern = RegExp(r'[\u4e00-\u9fff]');
  final leaks = <String>[];

  void checkText(String source, String? value) {
    if (value == null || value.isEmpty) return;
    if (allowedExact.contains(value.trim())) return;
    if (cjkPattern.hasMatch(value)) {
      leaks.add('$source: "$value"');
    }
  }

  for (final element in find.byType(Text).evaluate()) {
    final w = element.widget as Text;
    checkText('Text', w.data ?? w.textSpan?.toPlainText());
  }
  for (final element in find.byType(SelectableText).evaluate()) {
    final w = element.widget as SelectableText;
    checkText('SelectableText', w.data ?? w.textSpan?.toPlainText());
  }
  for (final element in find.byType(Tooltip).evaluate()) {
    final w = element.widget as Tooltip;
    checkText('Tooltip', w.message);
  }

  expect(
    leaks,
    isEmpty,
    reason: 'Found Chinese character leakage in English mode ($viewName): $leaks',
  );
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

  group('WCAG 2.1 AA contrast mathematical verification', () {
    void verifyThemeContrast(String label, ThemeData theme) {
      final scheme = theme.colorScheme;
      final semantic = theme.extension<AppSemanticColors>()!;
      final scaffoldBg = theme.scaffoldBackgroundColor;

      // Primary / text pairs (>= 4.5:1)
      _expectContrastAtLeast('$label onPrimary/primary', scheme.onPrimary, scheme.primary, 4.5);
      _expectContrastAtLeast('$label primary/cardBg', scheme.primary, semantic.cardBg, 4.5);
      _expectContrastAtLeast('$label primary/sidebarBg', scheme.primary, semantic.sidebarBg, 4.5);
      _expectContrastAtLeast('$label primary/scaffold', scheme.primary, scaffoldBg, 4.5);

      final primaryContainerOverSidebar = Color.alphaBlend(
        scheme.primaryContainer,
        semantic.sidebarBg,
      );
      final primaryContainerOverCard = Color.alphaBlend(
        scheme.primaryContainer,
        semantic.cardBg,
      );
      _expectContrastAtLeast(
        '$label onPrimaryContainer/primaryContainer(sidebar)',
        scheme.onPrimaryContainer,
        primaryContainerOverSidebar,
        4.5,
      );
      _expectContrastAtLeast(
        '$label onPrimaryContainer/primaryContainer(card)',
        scheme.onPrimaryContainer,
        primaryContainerOverCard,
        4.5,
      );

      for (final bgEntry in {
        'cardBg': semantic.cardBg,
        'sidebarBg': semantic.sidebarBg,
        'subtleBg': semantic.subtleBg,
        'scaffold': scaffoldBg,
      }.entries) {
        _expectContrastAtLeast(
          '$label onSurface/${bgEntry.key}',
          scheme.onSurface,
          bgEntry.value,
          4.5,
        );
        _expectContrastAtLeast(
          '$label onSurfaceVariant/${bgEntry.key}',
          scheme.onSurfaceVariant,
          bgEntry.value,
          4.5,
        );
      }

      // Success & warning semantic tokens + badge containers (>= 4.5:1)
      _expectContrastAtLeast('$label success/cardBg', semantic.success, semantic.cardBg, 4.5);
      _expectContrastAtLeast('$label warning/cardBg', semantic.warning, semantic.cardBg, 4.5);
      final successBadgeBg = Color.alphaBlend(
        semantic.successContainer,
        semantic.cardBg,
      );
      final warningBadgeBg = Color.alphaBlend(
        semantic.warningContainer,
        semantic.cardBg,
      );
      _expectContrastAtLeast(
        '$label onSuccessContainer/successContainer',
        semantic.onSuccessContainer,
        successBadgeBg,
        4.5,
      );
      _expectContrastAtLeast(
        '$label onWarningContainer/warningContainer',
        semantic.onWarningContainer,
        warningBadgeBg,
        4.5,
      );

      // Error tokens
      _expectContrastAtLeast('$label error/cardBg', scheme.error, semantic.cardBg, 4.5);
      _expectContrastAtLeast('$label onError/error', scheme.onError, scheme.error, 4.5);
      _expectContrastAtLeast(
        '$label onErrorContainer/errorContainer',
        scheme.onErrorContainer,
        scheme.errorContainer,
        4.5,
      );

      // Diff syntax & line number gutter contrasts (>= 4.5:1)
      _expectContrastAtLeast('$label diffAddText/diffAddBg', semantic.diffAddText, semantic.diffAddBg, 4.5);
      _expectContrastAtLeast('$label diffDelText/diffDelBg', semantic.diffDelText, semantic.diffDelBg, 4.5);
      _expectContrastAtLeast('$label diffHunkText/diffHunkBg', semantic.diffHunkText, semantic.diffHunkBg, 4.5);
      _expectContrastAtLeast('$label diffLineNumber/cardBg', semantic.diffLineNumber, semantic.cardBg, 4.5);
      _expectContrastAtLeast(
        '$label diffLineNumber/diffAddGutterBg',
        semantic.diffLineNumber,
        semantic.diffAddGutterBg,
        4.5,
      );
      _expectContrastAtLeast(
        '$label diffLineNumber/diffDelGutterBg',
        semantic.diffLineNumber,
        semantic.diffDelGutterBg,
        4.5,
      );

      // Non-text UI border contrast (>= 3.0:1, WCAG 1.4.11)
      _expectContrastAtLeast('$label outline/cardBg', scheme.outline, semantic.cardBg, 3.0);
    }

    test('AppTheme.light() satisfies WCAG 2.1 AA contrast ratios', () {
      verifyThemeContrast('Light', AppTheme.light());
    });

    test('AppTheme.dark() satisfies WCAG 2.1 AA contrast ratios', () {
      verifyThemeContrast('Dark', AppTheme.dark());
    });
  });

  group('ADR 0004 SyncHubView card & button budget', () {
    testWidgets('SyncHubView defaults to <=6 cards, <=18 buttons, no Command, no 3-step copy', (
      tester,
    ) async {
      await tester.binding.setSurfaceSize(const Size(1280, 1200));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final hub = HubController(
        catalogStore: _NoopCatalogStore(),
        webDavConfigStore: _NoopWebDavStore(),
        operationLogStore: OperationLogStore(persistToFile: false),
        initiallyLoading: false,
      );
      hub.webDavConfig = const WebDavConfig(
        enabled: true,
        serverUrl: 'https://dav.example.com',
        username: 'user',
        password: 'secret',
        remotePath: '/AgentHub',
        autoSync: false,
        autoPull: false,
        pollIntervalSeconds: WebDavConfig.defaultPollIntervalSeconds,
        pushDebounceSeconds: WebDavConfig.defaultPushDebounceSeconds,
      );
      addTearDown(hub.dispose);

      await tester.pumpWidget(
        ChangeNotifierProvider.value(
          value: hub,
          child: MaterialApp(
            theme: AppTheme.light(),
            home: Scaffold(
              body: SyncHubView(
                onOpenMcp: () {},
                onOpenLogs: () {},
                onOpenWebDavSettings: () {},
                onOpenChanges: (_) {},
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('三步批量同步流程'), findsNothing);
      expect(find.text('Command'), findsNothing);
      expect(find.text('批量同步与分发'), findsOneWidget);
      expect(find.text('云端同步'), findsOneWidget);
      expect(find.text('本机落地与分发'), findsOneWidget);

      final cardCount = find.byType(Card).evaluate().length;
      final buttonCount = find
          .byWidgetPredicate((w) => w is ButtonStyleButton)
          .evaluate()
          .length;
      expect(cardCount, lessThanOrEqualTo(6));
      expect(buttonCount, lessThanOrEqualTo(18));
    });
  });

  group('Compact sidebar (<780px) & cross-screen CTAs / popovers', () {
    testWidgets('<780px compact sidebar preserves badges, WebDAV indicator, locale toggle with 0 overflow', (
      tester,
    ) async {
      await tester.binding.setSurfaceSize(const Size(720, 820));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final logStore = OperationLogStore(persistToFile: false);
      final recorder = OperationLogRecorder(logStore);

      final hub = HubController(
        catalogStore: _NoopCatalogStore(const [
          McpServerEntry(
            id: HubMcpConstants.serverKey,
            name: 'Agent Hub',
            transport: McpTransport.http,
            enabled: false,
            builtIn: true,
          ),
          McpServerEntry(
            id: 'demo-mcp',
            name: 'Demo MCP',
            transport: McpTransport.stdio,
            command: 'node',
          ),
        ]),
        webDavConfigStore: _NoopWebDavStore(),
        operationLogStore: logStore,
        changeDiffService: _StubChangeDiffService(stubPendingCount: 3),
        initiallyLoading: false,
      );
      addTearDown(hub.dispose);
      await tester.runAsync(hub.load);
      await recorder.record(
        category: OperationLogCategory.sync,
        action: 'Test Failure',
        target: 'WebDAV',
        ok: false,
        message: 'Simulated failure',
      );
      hub.webDavConfig = const WebDavConfig(
        enabled: true,
        serverUrl: 'https://dav.example.com',
        username: 'user',
        password: 'secret',
        remotePath: '/AgentHub',
        autoSync: false,
        autoPull: false,
        pollIntervalSeconds: WebDavConfig.defaultPollIntervalSeconds,
        pushDebounceSeconds: WebDavConfig.defaultPushDebounceSeconds,
      );

      await tester.pumpWidget(
        ChangeNotifierProvider.value(value: hub, child: const McpHubApp()),
      );
      await tester.pumpAndSettle();

      final sidebarBox = tester.getSize(find.byType(AppSidebar));
      expect(sidebarBox.width, 64);

      // Badges for Changes (3), MCP (2), and failed Logs (1) remain present.
      expect(
        find.descendant(of: find.byType(AppSidebar), matching: find.text('3')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: find.byType(AppSidebar), matching: find.text('2')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: find.byType(AppSidebar), matching: find.text('1')),
        findsOneWidget,
      );
      // WebDAV indicator & locale toggle remain present.
      expect(
        find.descendant(
          of: find.byType(AppSidebar),
          matching: find.byIcon(Icons.cloud_done_outlined),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(of: find.byType(AppSidebar), matching: find.text('中文')),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);

      // Also verify minimum desktop window size 680x520 has 0 overflow.
      await tester.binding.setSurfaceSize(const Size(680, 520));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });

    testWidgets('ChangeDiffScreen renders mode-specific CTAs for uncommitted and pendingApply', (
      tester,
    ) async {
      await tester.binding.setSurfaceSize(const Size(1280, 820));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final diffService = _StubChangeDiffService(stubPendingCount: 0);
      final hub = HubController(
        catalogStore: _NoopCatalogStore(),
        webDavConfigStore: _NoopWebDavStore(),
        operationLogStore: OperationLogStore(persistToFile: false),
        changeDiffService: diffService,
        initiallyLoading: false,
      );
      addTearDown(hub.dispose);

      await tester.pumpWidget(
        ChangeNotifierProvider.value(
          value: hub,
          child: MaterialApp(
            theme: AppTheme.light(),
            home: Scaffold(
              body: ChangeDiffScreen(
                initialMode: DiffCompareMode.uncommitted,
                serviceOverride: diffService,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('上传 Hub 配置'), findsOneWidget);

      await tester.tap(find.text('待应用预览'));
      await tester.pumpAndSettle();
      expect(find.text('应用文件夹资源'), findsOneWidget);
    });

    testWidgets('WebDavSettingsScreen shows guidance banner after saving config', (
      tester,
    ) async {
      await tester.binding.setSurfaceSize(const Size(900, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final hub = HubController(
        catalogStore: _NoopCatalogStore(),
        webDavConfigStore: _NoopWebDavStore(),
        operationLogStore: OperationLogStore(persistToFile: false),
        initiallyLoading: false,
      );
      var disposed = false;
      void disposeHub() {
        if (!disposed) {
          disposed = true;
          hub.dispose();
        }
      }
      addTearDown(disposeHub);

      await tester.pumpWidget(
        ChangeNotifierProvider.value(
          value: hub,
          child: MaterialApp(
            theme: AppTheme.light(),
            home: const WebDavSettingsScreen(),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byType(Switch).first);
      await tester.pumpAndSettle();

      final fields = find.byType(TextFormField);
      await tester.enterText(fields.at(0), 'https://dav.example.com/dav/');
      await tester.enterText(fields.at(1), 'alice');
      await tester.enterText(fields.at(2), 'app-secret');

      await tester.scrollUntilVisible(
        find.text('保存'),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.tap(find.text('保存'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      expect(find.text('WebDAV 已保存 — 请按本机场景选择下一步'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
      disposeHub();
    });

    testWidgets('McpWorkbenchView uses "Write to Clients" and _ClientChip opens diagnostic popover', (
      tester,
    ) async {
      await AppLocale.setLanguage(AppLanguage.en);
      await tester.binding.setSurfaceSize(const Size(1280, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final temp = Directory.systemTemp.createTempSync('w3_m4_client_chip_');
      addTearDown(() async {
        await Future<void>.delayed(const Duration(milliseconds: 50));
        if (temp.existsSync()) temp.deleteSync(recursive: true);
      });

      await McpPaths.withProfile(temp, () async {
        final hub = HubController(
          catalogStore: _NoopCatalogStore(const [
            McpServerEntry(
              id: 'demo-mcp',
              name: 'Demo MCP',
              transport: McpTransport.stdio,
              command: 'node',
              args: ['server.js'],
            ),
          ]),
          webDavConfigStore: _NoopWebDavStore(),
          operationLogStore: OperationLogStore(persistToFile: false),
          initiallyLoading: false,
        );
        addTearDown(hub.dispose);
        stdout.writeln('[DBG] before refreshClientStatus');
        await tester.runAsync(hub.refreshClientStatus);
        stdout.writeln('[DBG] after refreshClientStatus');

        await tester.pumpWidget(
          ChangeNotifierProvider.value(
            value: hub,
            child: MaterialApp(
              theme: AppTheme.light(),
              home: const Scaffold(body: McpWorkbenchView()),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('Write to Clients'), findsOneWidget);
        expect(find.text('Write all'), findsNothing);

        await tester.tap(find.textContaining('Cursor ·'));
        await tester.pumpAndSettle();

        expect(find.text('Write to Cursor'), findsOneWidget);
      });
    });
  });

  group('English-mode 0-Chinese leakage & CONTEXT.md terminology sweep', () {
    testWidgets('Main views emit zero Chinese characters when AppLocale is English', (
      tester,
    ) async {
      await AppLocale.setLanguage(AppLanguage.en);
      await tester.binding.setSurfaceSize(const Size(1280, 1000));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final temp = Directory.systemTemp.createTempSync('w3_m4_en_leak_');
      addTearDown(() async {
        await Future<void>.delayed(const Duration(milliseconds: 50));
        if (temp.existsSync()) temp.deleteSync(recursive: true);
      });

      final logStore = OperationLogStore(persistToFile: false);
      final recorder = OperationLogRecorder(logStore);
      await recorder.record(
        category: OperationLogCategory.sync,
        action: 'Upload Hub configuration',
        target: 'WebDAV',
        ok: true,
        message: 'Uploaded 3 packages',
        pushedFiles: 3,
        durationMs: 120,
      );

      final agyHome = Directory(p.join(temp.path, '.gemini'))
        ..createSync(recursive: true);
      final agyConfig = Directory(p.join(agyHome.path, 'config'))
        ..createSync(recursive: true);
      final baselineZip = File(
        p.join(temp.path, 'snapshots', 'last_sync_baseline.zip'),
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
          'sample-skill',
          'SKILL.md',
        ),
      );
      late ChangeDiffService diffService;
      await tester.runAsync(() async {
        await skillFile.parent.create(recursive: true);
        await skillFile.writeAsString('# Sample\nOriginal line\n');
        final backupService = ConfigBackupService(
          resourceSourcesProvider: () sync* {
            yield ConfigBackupResourceSource(
              sourcePath: liveRes(
                AgentResourceKind.skill,
                SkillTarget.antigravity,
              ),
              zipPath: ConfigBackupPaths.resourceZipDir(
                AgentResourceKind.skill,
                SkillTarget.antigravity,
              ),
            );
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
        await skillFile.writeAsString('# Sample\nUpdated line\n');
      });

      await McpPaths.withProfile(temp, () async {
        final hub = HubController(
          catalogStore: _NoopCatalogStore(const [
            McpServerEntry(
              id: 'demo-stdio',
              name: 'Demo Stdio',
              transport: McpTransport.stdio,
              command: 'node',
              args: ['index.js'],
              notes: 'Sample English MCP',
            ),
          ]),
          webDavConfigStore: _NoopWebDavStore(),
          operationLogStore: logStore,
          changeDiffService: diffService,
          initiallyLoading: false,
        );
        hub.webDavConfig = const WebDavConfig(
          enabled: true,
          serverUrl: 'https://dav.example.com',
          username: 'user',
          password: 'secret',
          remotePath: '/AgentHub',
          autoSync: false,
          autoPull: false,
          pollIntervalSeconds: WebDavConfig.defaultPollIntervalSeconds,
          pushDebounceSeconds: WebDavConfig.defaultPushDebounceSeconds,
        );
        addTearDown(hub.dispose);
        await tester.runAsync(hub.refreshClientStatus);

        // 1. SyncHubView
        await tester.pumpWidget(
          ChangeNotifierProvider.value(
            value: hub,
            child: MaterialApp(
              theme: AppTheme.light(),
              home: Scaffold(
                body: SyncHubView(
                  onOpenMcp: () {},
                  onOpenLogs: () {},
                  onOpenWebDavSettings: () {},
                  onOpenChanges: (_) {},
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        _assertZeroChineseRendered(tester, 'SyncHubView');

        // 2. McpWorkbenchView
        await tester.pumpWidget(
          ChangeNotifierProvider.value(
            value: hub,
            child: MaterialApp(
              theme: AppTheme.light(),
              home: const Scaffold(body: McpWorkbenchView()),
            ),
          ),
        );
        await tester.pumpAndSettle();
        _assertZeroChineseRendered(tester, 'McpWorkbenchView');

        // 3. OperationLogsScreen
        await tester.pumpWidget(
          ChangeNotifierProvider.value(
            value: hub,
            child: MaterialApp(
              theme: AppTheme.light(),
              home: const Scaffold(body: OperationLogsScreen(embedded: true)),
            ),
          ),
        );
        await tester.pumpAndSettle();
        _assertZeroChineseRendered(tester, 'OperationLogsScreen');

        // 4. SettingsHubView (language switcher segment literally reads '中文')
        await tester.pumpWidget(
          ChangeNotifierProvider.value(
            value: hub,
            child: MaterialApp(
              theme: AppTheme.light(),
              home: const Scaffold(body: SettingsHubView()),
            ),
          ),
        );
        await tester.pumpAndSettle();
        _assertZeroChineseRendered(
          tester,
          'SettingsHubView',
          allowedExact: const {'中文'},
        );

        // 5. ChangeDiffScreen (real diffService spawns Isolate.run; pump via runAsync)
        await tester.pumpWidget(
          ChangeNotifierProvider.value(
            value: hub,
            child: MaterialApp(
              theme: AppTheme.light(),
              home: Scaffold(
                body: ChangeDiffScreen(serviceOverride: diffService),
              ),
            ),
          ),
        );
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump();
          if (find.text('sample-skill/SKILL.md').evaluate().isNotEmpty &&
              find.textContaining('Updated line').evaluate().isNotEmpty) {
            break;
          }
        }
        await tester.pump();
        _assertZeroChineseRendered(tester, 'ChangeDiffScreen');

        // 6. WebDavSettingsScreen (standalone includes language selector '中文')
        await tester.pumpWidget(
          ChangeNotifierProvider.value(
            value: hub,
            child: MaterialApp(
              theme: AppTheme.light(),
              home: const WebDavSettingsScreen(),
            ),
          ),
        );
        await tester.pumpAndSettle();
        _assertZeroChineseRendered(
          tester,
          'WebDavSettingsScreen',
          allowedExact: const {'中文'},
        );

        // 7. AppUpdateScreen
        final updateService = _StubAppUpdateService();
        addTearDown(updateService.dispose);
        await tester.pumpWidget(
          MaterialApp(
            theme: AppTheme.light(),
            home: AppUpdateScreen(service: updateService),
          ),
        );
        await tester.pumpAndSettle();
        _assertZeroChineseRendered(tester, 'AppUpdateScreen');
      });
    });

    test('CONTEXT.md and lib/ contain no forbidden terminology', () {
      final contextFile = File('CONTEXT.md');
      if (contextFile.existsSync()) {
        final contextMd = contextFile.readAsStringSync();
        expect(contextMd.contains('Open Code'), isFalse);
        expect(contextMd.contains('OpenCode'), isTrue);
        expect(contextMd.toLowerCase(), contains('deprecated'));
      }

      final dartFiles = Directory('lib')
          .listSync(recursive: true)
          .whereType<File>()
          .where((f) => f.path.endsWith('.dart'))
          .toList();
      expect(dartFiles, isNotEmpty);

      final violations = <String>[];
      for (final file in dartFiles) {
        final normalized = file.path.replaceAll('\\', '/');
        final lines = file.readAsLinesSync();
        for (var i = 0; i < lines.length; i++) {
          final line = lines[i];
          final lower = line.toLowerCase();
          if (lower.contains('official directory')) {
            violations.add('$normalized:${i + 1}: official directory');
          }
          if (lower.contains('write all')) {
            violations.add('$normalized:${i + 1}: Write all');
          }
          if (line.contains('Open Code')) {
            violations.add('$normalized:${i + 1}: Open Code');
          }
          // Backwards-compatibility input alias in AgentPlatformDefinition.tryParse
          if (lower.contains('open code') &&
              !(normalized.endsWith('lib/common/agent_platforms.dart') &&
                  line.contains("'open code'"))) {
            violations.add('$normalized:${i + 1}: open code (case-insensitive)');
          }
        }
      }
      expect(
        violations,
        isEmpty,
        reason: 'Forbidden terms found in lib/: $violations',
      );
    });
  });
}

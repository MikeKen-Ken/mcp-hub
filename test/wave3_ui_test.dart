import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mcp_hub/app.dart';
import 'package:mcp_hub/common/app_motion.dart';
import 'package:mcp_hub/controllers/hub_controller.dart';
import 'package:mcp_hub/features/change_diff/diff_models.dart';
import 'package:mcp_hub/features/change_diff/widgets/diff_file_list_pane.dart';
import 'package:mcp_hub/models/mcp_server_entry.dart';
import 'package:mcp_hub/screens/settings_hub_view.dart';
import 'package:mcp_hub/services/mcp_catalog_store.dart';
import 'package:mcp_hub/webdav/webdav_config.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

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

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  testWidgets('HomeScreen 切页保活 MCP 搜索词', (tester) async {
    final hub = HubController(
      catalogStore: _NoopCatalogStore(),
      webDavConfigStore: _NoopWebDavStore(),
      initiallyLoading: false,
    );
    addTearDown(hub.dispose);
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.binding.setSurfaceSize(const Size(1280, 900));

    await tester.pumpWidget(
      ChangeNotifierProvider.value(value: hub, child: const McpHubApp()),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('MCP 服务').first);
    await tester.pumpAndSettle();

    final searchField = find.byType(TextField).first;
    await tester.enterText(searchField, 'keep-my-query');
    await tester.pumpAndSettle();

    await tester.tap(find.text('同步中心').first);
    await tester.pumpAndSettle();

    await tester.tap(find.text('MCP 服务').first);
    await tester.pumpAndSettle();

    expect(find.text('keep-my-query'), findsOneWidget);
  });

  testWidgets('SettingsHubView 切换子页保留 WebDAV 未保存输入', (tester) async {
    final hub = HubController(
      catalogStore: _NoopCatalogStore(),
      webDavConfigStore: _NoopWebDavStore(),
      initiallyLoading: false,
    );
    addTearDown(hub.dispose);
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.binding.setSurfaceSize(const Size(1280, 900));

    await tester.pumpWidget(
      ChangeNotifierProvider.value(
        value: hub,
        child: const MaterialApp(
          home: Scaffold(body: SettingsHubView(initialTab: 1)),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // 启用 WebDAV 展开输入框
    await tester.tap(find.byType(Switch).first);
    await tester.pumpAndSettle();

    await tester.enterText(
      find.byType(TextFormField).first,
      'https://unsaved.example.com/dav/',
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('常规与外观'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('WebDAV 同步'));
    await tester.pumpAndSettle();

    expect(find.text('https://unsaved.example.com/dav/'), findsOneWidget);
  });

  testWidgets('DiffFileListPane 扁平化折叠/展开分组', (tester) async {
    final summary = DiffSummary(
      mode: DiffCompareMode.uncommitted,
      beforeLabel: 'before',
      afterLabel: 'after',
      computedAt: DateTime(2026, 1, 1),
      hasBaseline: true,
      items: const [
        FileDiffItem(
          key: 'skills/antigravity/a/SKILL.md',
          section: DiffSection.skill,
          displayPath: 'a/SKILL.md',
          status: FileChangeStatus.modified,
          isBinary: false,
          isTooLarge: false,
          canRestoreFromBefore: true,
        ),
        FileDiffItem(
          key: 'rules/antigravity/GEMINI.md',
          section: DiffSection.rule,
          displayPath: 'GEMINI.md',
          status: FileChangeStatus.added,
          isBinary: false,
          isTooLarge: false,
          canRestoreFromBefore: true,
        ),
      ],
    );

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 320,
            height: 600,
            child: DiffFileListPane(
              summary: summary,
              selectedKey: null,
              searchQuery: '',
              statusFilter: null,
              onSearchChanged: (_) {},
              onStatusFilterChanged: (_) {},
              onSelect: (_) {},
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('a/SKILL.md'), findsOneWidget);
    expect(find.text('GEMINI.md'), findsOneWidget);

    await tester.tap(find.text(DiffSection.skill.label));
    await tester.pumpAndSettle();
    expect(find.text('a/SKILL.md'), findsNothing);
    expect(find.text('GEMINI.md'), findsOneWidget);

    await tester.tap(find.text(DiffSection.skill.label));
    await tester.pumpAndSettle();
    expect(find.text('a/SKILL.md'), findsOneWidget);
  });

  testWidgets('全局 Esc 使用 maybePop 尊重 PopScope(canPop: false)', (tester) async {
    final hub = HubController(
      catalogStore: _NoopCatalogStore(),
      webDavConfigStore: _NoopWebDavStore(),
      initiallyLoading: false,
    );
    addTearDown(hub.dispose);
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.binding.setSurfaceSize(const Size(1280, 900));

    await tester.pumpWidget(
      ChangeNotifierProvider.value(value: hub, child: const McpHubApp()),
    );
    await tester.pumpAndSettle();

    final ctx = tester.element(find.byType(Navigator).first);
    unawaited(
      pushAppPage<void>(
        ctx,
        const PopScope(
          canPop: false,
          child: Scaffold(body: Center(child: Text('LOCKED_ROUTE'))),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('LOCKED_ROUTE'), findsOneWidget);

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.text('LOCKED_ROUTE'), findsOneWidget);
  });
}

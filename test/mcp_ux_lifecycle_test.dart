import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mcp_hub/common/app_locale.dart';
import 'package:mcp_hub/common/process_runner.dart';
import 'package:mcp_hub/controllers/hub_controller.dart';
import 'package:mcp_hub/features/local_mcp/edit_server_dialog.dart';
import 'package:mcp_hub/features/local_mcp/mcp_workbench_view.dart';
import 'package:mcp_hub/features/local_mcp/server_logs_dialog.dart';
import 'package:mcp_hub/features/local_mcp/server_tile.dart';
import 'package:mcp_hub/features/operation_logs/operation_logs.dart';
import 'package:mcp_hub/models/mcp_management_kind.dart';
import 'package:mcp_hub/models/mcp_server_entry.dart';
import 'package:mcp_hub/models/mcp_transport.dart';
import 'package:mcp_hub/services/hub_mcp_constants.dart';
import 'package:mcp_hub/services/mcp_catalog_store.dart';
import 'package:mcp_hub/services/mcp_paths_io.dart';
import 'package:mcp_hub/services/mcp_process_manager.dart';
import 'package:mcp_hub/services/mcp_repo_service.dart';
import 'package:mcp_hub/services/mcp_server_runtime_resolver.dart';
import 'package:mcp_hub/webdav/webdav_config.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _NoopWebDavStore extends WebDavConfigStore {
  @override
  Future<WebDavConfig> load() async => WebDavConfig.empty;

  @override
  Future<void> save(WebDavConfig config) async {}
}

class _FakeRepoService extends McpRepoService {
  _FakeRepoService(this.serversRootPath);

  final String serversRootPath;
  final List<String> clonedIds = [];
  final Set<String> gitManagedPaths = {};

  @override
  Future<bool> isHubGitCheckout(String? localPath) async {
    if (localPath == null) return false;
    if (gitManagedPaths.contains(localPath)) return true;
    return super.isHubGitCheckout(localPath);
  }

  @override
  Future<McpRepoCloneResult> clone({
    required String id,
    required String repoUrl,
  }) async {
    clonedIds.add(id);
    final target = p.join(serversRootPath, id);
    await Directory(p.join(target, '.git')).create(recursive: true);
    gitManagedPaths.add(target);
    return McpRepoCloneResult(
      ok: true,
      message: 'Cloned $id',
      localPath: target,
    );
  }
}

class _FakeProcessManager extends McpProcessManager {
  final Map<String, McpProcessState> _fakeStates = {};
  final Map<String, List<String>> _fakeOutputs = {};
  final List<String> startedIds = [];

  void seedCrash(
    String id, {
    required String lastError,
    required List<String> outputLines,
  }) {
    _fakeOutputs[id] = List<String>.from(outputLines);
    _fakeStates[id] = McpProcessState(
      status: McpProcessStatus.error,
      lastError: lastError,
      recentOutput: List<String>.unmodifiable(outputLines),
    );
    onStateChanged?.call();
  }

  @override
  McpProcessState stateFor(String id) =>
      _fakeStates[id] ?? super.stateFor(id);

  @override
  List<String> outputLinesFor(String id) =>
      _fakeOutputs[id] ?? super.outputLinesFor(id);

  @override
  Future<McpProcessState> start(McpServerEntry server) async {
    startedIds.add(server.id);
    final state = const McpProcessState(
      status: McpProcessStatus.running,
      pid: 4242,
    );
    _fakeStates[server.id] = state;
    onStateChanged?.call();
    return state;
  }

  @override
  Future<void> stop(String id) async {
    _fakeStates[id] = const McpProcessState(status: McpProcessStatus.stopped);
    onStateChanged?.call();
  }
}

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await AppLocale.setLanguage(AppLanguage.zh);
    ProcessRunner.clearWindowsExecutableCache();
  });

  Future<void> pumpUntil(
    WidgetTester tester,
    bool Function() condition, {
    Duration timeout = const Duration(seconds: 10),
  }) async {
    final sw = Stopwatch()..start();
    while (!condition() && sw.elapsed < timeout) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump(const Duration(milliseconds: 20));
    }
    expect(condition(), isTrue, reason: 'Timed out waiting for test condition');
  }

  group('W2-M3 McpProcessManager ring buffer & error exit status', () {
    test(
      'caps captured stdout/stderr at 200 lines and transitions non-zero exit to error',
      () async {
        final states = <McpProcessState>[];
        late final McpProcessManager manager;
        manager = McpProcessManager(
          onStateChanged: () => states.add(manager.stateFor('crash-proc')),
        );
        addTearDown(manager.stopAll);

        final scriptCommand = Platform.isWindows ? 'powershell.exe' : 'sh';
        final scriptArgs = Platform.isWindows
            ? [
                '-NoProfile',
                '-NonInteractive',
                '-Command',
                '1..215 | ForEach-Object { Write-Output ("out-line-" + \$_) }; [Console]::Error.WriteLine("err-boom-line"); exit 7',
              ]
            : [
                '-c',
                'i=1; while [ \$i -le 215 ]; do echo "out-line-\$i"; i=\$((i+1)); done; echo "err-boom-line" >&2; exit 7',
              ];

        await manager.start(
          McpServerEntry(
            id: 'crash-proc',
            name: 'Crash Proc',
            transport: McpTransport.stdio,
            command: scriptCommand,
            args: scriptArgs,
          ),
        );

        final deadline = Stopwatch()..start();
        while (manager.stateFor('crash-proc').status != McpProcessStatus.error &&
            deadline.elapsed < const Duration(seconds: 10)) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }

        final finalState = manager.stateFor('crash-proc');
        expect(finalState.status, McpProcessStatus.error);
        expect(finalState.lastError, '进程异常退出，退出码 7');

        final lines = manager.outputLinesFor('crash-proc');
        expect(lines.length, McpProcessManager.maxOutputLines);
        expect(lines.length, 200);
        // Oldest lines evicted; latest stdout + stderr preserved.
        expect(lines.first, isNot('[stdout] out-line-1'));
        expect(lines.last, '[stderr] err-boom-line');
        expect(finalState.recentOutput, equals(lines));

        // Verify unmodifiable copy returned.
        expect(() => lines.add('tamper'), throwsUnsupportedError);
      },
    );

    test(
      'intentional stop() transitions to stopped instead of error',
      () async {
        final manager = McpProcessManager();
        addTearDown(manager.stopAll);

        final server = McpServerEntry(
          id: 'sleep-proc',
          name: 'Sleep Proc',
          transport: McpTransport.stdio,
          command: Platform.isWindows ? 'powershell.exe' : 'sleep',
          args: Platform.isWindows
              ? [
                  '-NoProfile',
                  '-NonInteractive',
                  '-Command',
                  'Start-Sleep -Seconds 30',
                ]
              : ['30'],
        );

        final started = await manager.start(server);
        expect(started.status, McpProcessStatus.running);

        await manager.stop(server.id);
        final stopped = manager.stateFor(server.id);
        expect(stopped.status, McpProcessStatus.stopped);
        expect(stopped.lastError, isNull);
      },
    );
  });

  group('W2-M3 McpServerRuntimeResolver needsClone', () {
    test(
      'sets needsClone=true when repoUrl is present and !gitManaged, false when gitManaged=true',
      () async {
        final temp = await Directory.systemTemp.createTemp('w2_m3_resolver_');
        addTearDown(() async {
          if (await temp.exists()) await temp.delete(recursive: true);
        });

        await McpPaths.withProfile(temp, () async {
          final hub = HubController(
            webDavConfigStore: _NoopWebDavStore(),
            operationLogStore: OperationLogStore(persistToFile: false),
            initiallyLoading: false,
          );
          addTearDown(hub.dispose);

          final server = McpServerEntry(
            id: 'git-mcp',
            name: 'Git MCP',
            transport: McpTransport.stdio,
            repoUrl: 'https://github.com/org/git-mcp.git',
            localPath: p.join(McpPaths.serversRoot, 'git-mcp'),
            command: 'node',
            args: const ['index.js'],
            enabled: true,
          );

          final uncloned = McpServerRuntimeResolver.resolve(
            server: server,
            hubHost: hub.hubMcpHost,
            processState: const McpProcessState(status: McpProcessStatus.stopped),
            gitManaged: false,
          );
          expect(uncloned.kind, McpManagementKind.hubGitStdio);
          expect(uncloned.needsClone, isTrue);
          expect(uncloned.canStart, isFalse);
          expect(uncloned.canUpdate, isFalse);
          expect(uncloned.phaseBadgeLabel, '待克隆');
          expect(uncloned.toJson()['needsClone'], isTrue);

          final cloned = McpServerRuntimeResolver.resolve(
            server: server,
            hubHost: hub.hubMcpHost,
            processState: const McpProcessState(status: McpProcessStatus.stopped),
            gitManaged: true,
          );
          expect(cloned.needsClone, isFalse);
          expect(cloned.canStart, isTrue);
          expect(cloned.canUpdate, isTrue);
          expect(cloned.phaseBadgeLabel, '已停止');
          expect(cloned.toJson()['needsClone'], isFalse);
          expect(uncloned, isNot(equals(cloned)));
        });
      },
    );
  });

  group('W2-M3 ServerTile, McpWorkbenchView, EditServerDialog & ServerLogsDialog', () {
    testWidgets(
      'shows Clone button & missing-repos banner for uncloned Git MCPs and clones on tap',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(1280, 1400));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final temp = Directory.systemTemp.createTempSync('w2_m3_clone_ui_');
        addTearDown(() async {
          await Future<void>.delayed(const Duration(milliseconds: 50));
          try {
            if (temp.existsSync()) temp.deleteSync(recursive: true);
          } catch (_) {}
        });

        await McpPaths.withProfile(temp, () async {
          final repoService = _FakeRepoService(McpPaths.serversRoot);
          final processManager = _FakeProcessManager();
          final catalogStore = McpCatalogStore();
          final gitA = McpServerEntry(
            id: 'git-alpha',
            name: 'Git Alpha',
            transport: McpTransport.stdio,
            repoUrl: 'https://github.com/org/git-alpha.git',
            localPath: p.join(McpPaths.serversRoot, 'git-alpha'),
            command: 'node',
            args: const ['index.js'],
            enabled: true,
          );
          final gitB = McpServerEntry(
            id: 'git-beta',
            name: 'Git Beta',
            transport: McpTransport.stdio,
            repoUrl: 'https://github.com/org/git-beta.git',
            localPath: p.join(McpPaths.serversRoot, 'git-beta'),
            command: 'node',
            args: const ['index.js'],
            enabled: false,
          );
          await tester.runAsync(() async {
            await catalogStore.save([
              const McpServerEntry(
                id: HubMcpConstants.serverKey,
                name: 'Agent Hub',
                transport: McpTransport.http,
                enabled: false,
                builtIn: true,
              ),
              gitA,
              gitB,
            ]);
          });

          final hub = HubController(
            catalogStore: catalogStore,
            repoService: repoService,
            processManager: processManager,
            webDavConfigStore: _NoopWebDavStore(),
            operationLogStore: OperationLogStore(persistToFile: false),
          );
          addTearDown(hub.dispose);

          await tester.runAsync(hub.load);

          await tester.pumpWidget(
            ChangeNotifierProvider.value(
              value: hub,
              child: const MaterialApp(
                home: Scaffold(body: McpWorkbenchView()),
              ),
            ),
          );
          await tester.pumpAndSettle();

          // Uncloned banner and per-tile Clone buttons appear.
          expect(find.text('克隆缺失仓库'), findsOneWidget);
          expect(find.text('待克隆'), findsNWidgets(2));
          expect(find.text('克隆仓库'), findsNWidgets(2));

          // Tap single-tile Clone button for git-alpha.
          await tester.ensureVisible(find.text('克隆仓库').first);
          await tester.tap(find.text('克隆仓库').first);
          await pumpUntil(
            tester,
            () =>
                !hub.isNeedsClone(hub.serverById('git-alpha')!) &&
                find.byType(CircularProgressIndicator).evaluate().isEmpty,
          );
          await tester.pumpAndSettle();

          expect(repoService.clonedIds, contains('git-alpha'));
          expect(hub.isNeedsClone(hub.serverById('git-alpha')!), isFalse);
          expect(find.text('克隆仓库'), findsOneWidget);

          // Tap missing-repos banner button for remaining git-beta.
          await tester.ensureVisible(find.text('克隆缺失仓库'));
          await tester.tap(find.text('克隆缺失仓库'));
          await pumpUntil(
            tester,
            () =>
                !hub.isNeedsClone(hub.serverById('git-beta')!) &&
                find.byType(CircularProgressIndicator).evaluate().isEmpty,
          );
          await tester.pumpAndSettle();

          expect(repoService.clonedIds, contains('git-beta'));
          expect(find.text('克隆缺失仓库'), findsNothing);
          expect(find.text('待克隆'), findsNothing);
        });
      },
    );

    testWidgets(
      'EditServerDialog edits server name, args, and env with plaintext visibility toggle',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(1280, 900));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final temp = Directory.systemTemp.createTempSync('w2_m3_edit_ui_');
        addTearDown(() async {
          await Future<void>.delayed(const Duration(milliseconds: 50));
          try {
            if (temp.existsSync()) temp.deleteSync(recursive: true);
          } catch (_) {}
        });

        await McpPaths.withProfile(temp, () async {
          final catalogStore = McpCatalogStore();
          const server = McpServerEntry(
            id: 'demo-stdio',
            name: 'Demo Stdio',
            transport: McpTransport.stdio,
            command: 'npx',
            args: ['-y', 'demo-pkg'],
            env: {'API_SECRET': 'initial-secret'},
            enabled: false,
          );
          await tester.runAsync(() async {
            await catalogStore.save([
              const McpServerEntry(
                id: HubMcpConstants.serverKey,
                name: 'Agent Hub',
                transport: McpTransport.http,
                enabled: false,
                builtIn: true,
              ),
              server,
            ]);
          });

          final hub = HubController(
            catalogStore: catalogStore,
            webDavConfigStore: _NoopWebDavStore(),
            operationLogStore: OperationLogStore(persistToFile: false),
          );
          addTearDown(hub.dispose);
          await tester.runAsync(hub.load);

          await tester.pumpWidget(
            ChangeNotifierProvider.value(
              value: hub,
              child: const MaterialApp(
                home: Scaffold(body: ServerTile(serverId: 'demo-stdio')),
              ),
            ),
          );
          await tester.pumpAndSettle();

          await tester.tap(find.text('编辑'));
          await tester.pumpAndSettle();

          expect(find.byType(EditServerDialog), findsOneWidget);

          // Existing env value field must default to obscured (obscureText == true).
          final secretFieldBefore = tester.widget<TextField>(
            find.widgetWithText(TextField, 'initial-secret'),
          );
          expect(secretFieldBefore.obscureText, isTrue);

          // Toggle plaintext visibility on the env row.
          await tester.tap(find.byIcon(Icons.visibility_outlined));
          await tester.pumpAndSettle();

          final secretFieldAfter = tester.widget<TextField>(
            find.widgetWithText(TextField, 'initial-secret'),
          );
          expect(secretFieldAfter.obscureText, isFalse);

          // Edit server name, args, and add a new env row.
          await tester.enterText(
            find.widgetWithText(TextField, 'Demo Stdio'),
            'Demo Stdio Updated',
          );
          await tester.enterText(
            find.widgetWithText(TextField, '-y demo-pkg'),
            '-y demo-pkg --verbose',
          );
          await tester.ensureVisible(find.text('添加环境变量'));
          await tester.tap(find.text('添加环境变量'));
          await tester.pumpAndSettle();

          final keyFields = find.widgetWithText(TextField, '变量名');
          final valFields = find.widgetWithText(TextField, '值');
          await tester.ensureVisible(keyFields.last);
          await tester.enterText(keyFields.last, 'NEW_TOKEN');
          await tester.ensureVisible(valFields.last);
          await tester.enterText(valFields.last, 'xyz-999');

          await tester.tap(find.text('保存'));
          await pumpUntil(
            tester,
            () =>
                hub.serverById('demo-stdio')?.name == 'Demo Stdio Updated' &&
                find.byType(EditServerDialog).evaluate().isEmpty,
          );
          await tester.pumpAndSettle();

          expect(find.byType(EditServerDialog), findsNothing);
          final updated = hub.serverById('demo-stdio')!;
          expect(updated.name, 'Demo Stdio Updated');
          expect(updated.args, ['-y', 'demo-pkg', '--verbose']);
          expect(updated.env['API_SECRET'], 'initial-secret');
          expect(updated.env['NEW_TOKEN'], 'xyz-999');
        });
      },
    );

    testWidgets(
      'crashed server shows error banner, opens ServerLogsDialog with stderr, and restarts',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(1280, 900));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final temp = Directory.systemTemp.createTempSync('w2_m3_error_ui_');
        addTearDown(() async {
          await Future<void>.delayed(const Duration(milliseconds: 50));
          try {
            if (temp.existsSync()) temp.deleteSync(recursive: true);
          } catch (_) {}
        });

        await McpPaths.withProfile(temp, () async {
          final processManager = _FakeProcessManager();
          final catalogStore = McpCatalogStore();
          const server = McpServerEntry(
            id: 'crash-ui-mcp',
            name: 'Crash UI MCP',
            transport: McpTransport.stdio,
            command: 'node',
            args: ['server.js'],
            enabled: false,
          );
          await tester.runAsync(() async {
            await catalogStore.save([
              const McpServerEntry(
                id: HubMcpConstants.serverKey,
                name: 'Agent Hub',
                transport: McpTransport.http,
                enabled: false,
                builtIn: true,
              ),
              server,
            ]);
          });

          final hub = HubController(
            catalogStore: catalogStore,
            processManager: processManager,
            webDavConfigStore: _NoopWebDavStore(),
            operationLogStore: OperationLogStore(persistToFile: false),
          );
          processManager.onStateChanged = hub.notifyListeners;
          addTearDown(hub.dispose);
          await tester.runAsync(hub.load);

          processManager.seedCrash(
            'crash-ui-mcp',
            lastError: 'Process exited with code 2',
            outputLines: const [
              '[stdout] booting server...',
              '[stderr] Error: EADDRINUSE port 3000',
            ],
          );

          await tester.pumpWidget(
            ChangeNotifierProvider.value(
              value: hub,
              child: const MaterialApp(
                home: Scaffold(body: ServerTile(serverId: 'crash-ui-mcp')),
              ),
            ),
          );
          await tester.pumpAndSettle();

          // Selectable error banner + stderr snippet + Restart + View Output buttons.
          expect(find.text('Process exited with code 2'), findsOneWidget);
          expect(
            find.text('[stderr] Error: EADDRINUSE port 3000'),
            findsOneWidget,
          );
          expect(find.text('查看输出日志'), findsOneWidget);
          expect(find.text('重启'), findsOneWidget);

          // Open ServerLogsDialog and verify captured stdout/stderr + copy button.
          await tester.tap(find.text('查看输出日志'));
          await tester.pumpAndSettle();

          expect(find.byType(ServerLogsDialog), findsOneWidget);
          expect(
            find.descendant(
              of: find.byType(ServerLogsDialog),
              matching: find.textContaining('[stdout] booting server...'),
            ),
            findsOneWidget,
          );
          expect(
            find.descendant(
              of: find.byType(ServerLogsDialog),
              matching: find.textContaining('[stderr] Error: EADDRINUSE port 3000'),
            ),
            findsOneWidget,
          );

          // Mock clipboard check & close.
          String? copiedText;
          tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
            SystemChannels.platform,
            (call) async {
              if (call.method == 'Clipboard.setData') {
                copiedText = (call.arguments as Map)['text'] as String?;
              }
              return null;
            },
          );
          addTearDown(
            () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
              SystemChannels.platform,
              null,
            ),
          );

          await tester.tap(find.text('复制日志'));
          await tester.pumpAndSettle();
          expect(
            copiedText,
            '[stdout] booting server...\n[stderr] Error: EADDRINUSE port 3000',
          );

          await tester.tap(find.text('关闭'));
          await tester.pumpAndSettle();
          expect(find.byType(ServerLogsDialog), findsNothing);

          // Tap Restart and verify startServer was called and status transitioned to Running.
          await tester.tap(find.text('重启'));
          await pumpUntil(
            tester,
            () => processManager.startedIds.contains('crash-ui-mcp'),
          );
          await tester.pumpAndSettle();

          expect(processManager.startedIds, contains('crash-ui-mcp'));
          expect(find.textContaining('运行中'), findsOneWidget);
        });
      },
    );
  });
}

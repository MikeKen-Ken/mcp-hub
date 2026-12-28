import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mcp_hub/common/app_locale.dart';
import 'package:mcp_hub/controllers/hub_controller.dart';
import 'package:mcp_hub/features/app_update/app_update_installer.dart';
import 'package:mcp_hub/features/app_update/github_release_client.dart';
import 'package:mcp_hub/features/app_update/github_release_models.dart';
import 'package:mcp_hub/features/operation_logs/operation_logs.dart';
import 'package:mcp_hub/models/mcp_server_entry.dart';
import 'package:mcp_hub/models/mcp_transport.dart';
import 'package:mcp_hub/services/mcp_catalog_store.dart';
import 'package:mcp_hub/services/mcp_paths_io.dart';
import 'package:mcp_hub/services/mcp_process_manager.dart';
import 'package:mcp_hub/services/windows_detached_launcher.dart';
import 'package:mcp_hub/services/windows_job_object.dart';
import 'package:mcp_hub/webdav/webdav_config.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

class _TestCatalogStore extends McpCatalogStore {
  @override
  Future<List<McpServerEntry>> load() async => const [];

  @override
  Future<void> save(List<McpServerEntry> servers) async {}
}

class _TestWebDavConfigStore extends WebDavConfigStore {
  @override
  Future<WebDavConfig> load() async => WebDavConfig.empty;

  @override
  Future<void> save(WebDavConfig config) async {}
}

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await AppLocale.setLanguage(AppLanguage.en);
  });

  group('WindowsJobObject (pure dart:ffi) & McpProcessManager assignment', () {
    test('WindowsJobObject.create() smoke test, PID assignment, and idempotent close', () async {
      final job = WindowsJobObject.create();
      addTearDown(job.close);

      expect(job.isSupported, Platform.isWindows);
      if (!Platform.isWindows) {
        expect(job.isActive, isFalse);
        expect(job.assignPid(pid), isFalse);
        job.close();
        return;
      }

      expect(job.isActive, isTrue);
      expect(job.handleForTest, isNonZero);
      expect(job.assignPid(0), isFalse);
      expect(job.assignPid(-1), isFalse);

      final child = await Process.start(
        'cmd',
        const ['/c', 'ping -n 6 127.0.0.1 >nul'],
      );
      addTearDown(() async {
        try {
          child.kill(ProcessSignal.sigkill);
        } catch (_) {}
      });

      expect(job.assignPid(child.pid), isTrue);

      job.close();
      expect(job.isActive, isFalse);
      expect(job.handleForTest, 0);
      // Idempotent second close and post-close assignPid safely returns false.
      job.close();
      expect(job.assignPid(child.pid), isFalse);
    });

    test('McpProcessManager assigns spawned process to WindowsJobObject and closes on dispose', () async {
      if (!Platform.isWindows) return;

      final pm = McpProcessManager();
      addTearDown(pm.dispose);

      const server = McpServerEntry(
        id: 'job-probe-stdio',
        name: 'Job Probe',
        transport: McpTransport.stdio,
        command: 'cmd',
        args: ['/c', 'ping -n 6 127.0.0.1 >nul'],
        enabled: true,
      );

      final state = await pm.start(server);
      expect(state.status, McpProcessStatus.running);
      expect(state.pid, isNotNull);

      final job = pm.jobObjectForTest;
      expect(job, isNotNull);
      expect(job!.isActive, isTrue);
      expect(job.handleForTest, isNonZero);

      await pm.dispose();
      expect(pm.jobObjectForTest, isNull);
      expect(job.isActive, isFalse);
    });
  });

  group('GithubReleaseClient HTTPS-only redirect guard', () {
    test('blocks HTTP and non-HTTPS redirect targets and missing Location headers', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      server.listen((req) async {
        switch (req.uri.path) {
          case '/redirect-http':
            req.response.statusCode = HttpStatus.found;
            req.response.headers.set(
              HttpHeaders.locationHeader,
              'http://127.0.0.1:${server.port}/payload.zip',
            );
            await req.response.close();
          case '/redirect-ftp':
            req.response.statusCode = HttpStatus.movedPermanently;
            req.response.headers.set(
              HttpHeaders.locationHeader,
              'ftp://example.com/payload.zip',
            );
            await req.response.close();
          case '/redirect-relative-on-http':
            req.response.statusCode = HttpStatus.temporaryRedirect;
            req.response.headers.set(HttpHeaders.locationHeader, '/next.zip');
            await req.response.close();
          case '/redirect-missing-location':
            req.response.statusCode = HttpStatus.permanentRedirect;
            await req.response.close();
          default:
            req.response.statusCode = HttpStatus.ok;
            req.response.write('should-never-reach');
            await req.response.close();
        }
      });

      final temp = await Directory.systemTemp.createTemp('gh_redirect_guard_');
      addTearDown(() async {
        if (await temp.exists()) await temp.delete(recursive: true);
      });

      final client = GithubReleaseClient();
      addTearDown(client.close);

      for (final path in const [
        '/redirect-http',
        '/redirect-ftp',
        '/redirect-relative-on-http',
        '/redirect-missing-location',
      ]) {
        final dest = File(p.join(temp.path, 'out_${path.hashCode}.zip'));
        final asset = GithubReleaseAsset(
          name: 'McpHub-0.1.77-windows-x86-64.zip',
          browserDownloadUrl: 'http://127.0.0.1:${server.port}$path',
          size: 0,
          updatedAt: null,
        );
        await expectLater(
          client.downloadAsset(asset, dest),
          throwsStateError,
          reason: 'downloadAsset must block $path',
        );
        expect(await dest.exists(), isFalse);

        await expectLater(
          client.headExistsForTest(
            Uri.parse('http://127.0.0.1:${server.port}$path'),
          ),
          throwsStateError,
          reason: 'headExists must block $path',
        );
      }
    });
  });

  group('AppUpdateInstaller onBeforeExit / shutdown() & absolute PowerShell path', () {
    test('resolveWindowsPowerShellPath uses SystemRoot absolute path and falls back safely', () {
      final expected = p.join(
        r'D:\WinRoot',
        'System32',
        'WindowsPowerShell',
        'v1.0',
        'powershell.exe',
      );
      expect(
        AppUpdateInstaller.resolveWindowsPowerShellPath(
          environment: const {'SystemRoot': r'D:\WinRoot'},
          fileExistsSync: (path) => path == expected,
        ),
        expected,
      );
      expect(
        AppUpdateInstaller.resolveWindowsPowerShellPath(
          environment: const {'SYSTEMROOT': r'E:\Windows'},
          fileExistsSync: (_) => true,
        ),
        p.join(
          r'E:\Windows',
          'System32',
          'WindowsPowerShell',
          'v1.0',
          'powershell.exe',
        ),
      );
      expect(
        AppUpdateInstaller.resolveWindowsPowerShellPath(
          environment: const {'SystemRoot': r'C:\MissingWin'},
          fileExistsSync: (_) => false,
        ),
        'powershell.exe',
      );
    });

    test('applyWindowsZipUpdate awaits hub.shutdown() before launching updater and calling exit(0)', () async {
      if (!Platform.isWindows) return;

      final temp = await Directory.systemTemp.createTemp('upd_shutdown_order_');
      addTearDown(() async {
        if (await temp.exists()) await temp.delete(recursive: true);
      });

      final payloadDir = Directory(p.join(temp.path, 'payload'))
        ..createSync(recursive: true);
      File(p.join(payloadDir.path, 'mcp_hub.exe')).writeAsBytesSync([1, 2, 3]);

      await McpPaths.withProfile(temp, () async {
        final hub = HubController(
          catalogStore: _TestCatalogStore(),
          webDavConfigStore: _TestWebDavConfigStore(),
          operationLogStore: OperationLogStore(persistToFile: false),
          initiallyLoading: false,
        );
        addTearDown(hub.dispose);

        await hub.hubMcpHost.start(port: 0);
        expect(hub.hubMcpHost.isRunning, isTrue);

        final events = <String>[];
        String? capturedExecutable;
        List<String>? capturedArgs;
        int? capturedExitCode;
        var closeCount = 0;

        final installer = AppUpdateInstaller();
        await installer.applyWindowsZipUpdate(
          payloadDir,
          publishedAt: DateTime.utc(2026, 12, 27, 12, 0),
          launchGracePeriod: Duration.zero,
          onBeforeExit: () async {
            events.add('onBeforeExit:start');
            await hub.shutdown();
            expect(hub.hubMcpHost.isRunning, isFalse);
            events.add('onBeforeExit:done');
          },
          launchDetached: (executable, arguments) async {
            events.add('launchDetached');
            capturedExecutable = executable;
            capturedArgs = arguments;
            return WindowsLaunchedProcess.forTest(
              pid: 999999,
              onClose: () => closeCount++,
            );
          },
          exitProcess: (code) {
            events.add('exitProcess:$code');
            capturedExitCode = code;
          },
        );

        expect(events, [
          'onBeforeExit:start',
          'onBeforeExit:done',
          'launchDetached',
          'exitProcess:0',
        ]);
        expect(capturedExitCode, 0);
        expect(closeCount, 1);

        final expectedPs = AppUpdateInstaller.resolveWindowsPowerShellPath();
        expect(capturedExecutable, expectedPs);
        expect(p.isAbsolute(capturedExecutable!), isTrue);
        expect(
          capturedExecutable!.toLowerCase(),
          endsWith(r'\system32\windowspowershell\v1.0\powershell.exe'),
        );

        final args = capturedArgs!;
        final fileFlagIndex = args.indexOf('-File');
        expect(fileFlagIndex, isNonNegative);
        final scriptPath = args[fileFlagIndex + 1];
        final scriptFile = File(scriptPath);
        addTearDown(() async {
          if (await scriptFile.exists()) await scriptFile.delete();
        });
        expect(await scriptFile.exists(), isTrue);
        final rawBytes = await scriptFile.readAsBytes();
        // UTF-8 BOM (EF BB BF) followed by ASCII-only PowerShell script.
        expect(rawBytes.sublist(0, 3), [0xEF, 0xBB, 0xBF]);
        final scriptText = utf8.decode(rawBytes.sublist(3));
        expect(scriptText, contains('Get-HubDigest'));
        expect(
          scriptText.codeUnits.every((unit) => unit <= 0x7F),
          isTrue,
          reason: 'Updater PowerShell script must remain pure ASCII',
        );
      });
    });

    test('applyWindowsZipUpdate throws and does not call exit(0) when updater exits prematurely', () async {
      if (!Platform.isWindows) return;

      final temp = await Directory.systemTemp.createTemp('upd_early_exit_');
      addTearDown(() async {
        if (await temp.exists()) await temp.delete(recursive: true);
      });

      final payloadDir = Directory(p.join(temp.path, 'payload'))
        ..createSync(recursive: true);
      File(p.join(payloadDir.path, 'mcp_hub.exe')).writeAsBytesSync([1, 2, 3]);

      var exitCalled = false;
      var closeCount = 0;
      String? capturedScriptPath;

      final installer = AppUpdateInstaller();
      await expectLater(
        installer.applyWindowsZipUpdate(
          payloadDir,
          launchGracePeriod: Duration.zero,
          launchDetached: (executable, arguments) async {
            final idx = arguments.indexOf('-File');
            if (idx >= 0) capturedScriptPath = arguments[idx + 1];
            return WindowsLaunchedProcess.forTest(
              pid: 999999,
              exitCodeProvider: () => 0,
              onClose: () => closeCount++,
            );
          },
          exitProcess: (_) {
            exitCalled = true;
          },
        ),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('0'),
          ),
        ),
      );

      if (capturedScriptPath != null) {
        final scriptFile = File(capturedScriptPath!);
        if (await scriptFile.exists()) await scriptFile.delete();
      }
      expect(exitCalled, isFalse);
      expect(closeCount, 1);
    });
  });

  group('WindowsDetachedLauncher', () {
    test('quoteWindowsArgument and buildWindowsCommandLine handle CRT quoting rules', () {
      expect(quoteWindowsArgument('plain'), 'plain');
      expect(quoteWindowsArgument(r'C:\Windows\System32\powershell.exe'),
          r'C:\Windows\System32\powershell.exe');
      expect(quoteWindowsArgument(''), '""');
      expect(
        quoteWindowsArgument(r'C:\upd & test (1)\a|b^c%d' "'" r'e\'),
        r'"C:\upd & test (1)\a|b^c%d' "'" r'e\\"',
      );
      expect(quoteWindowsArgument('a"b'), r'"a\"b"');
      expect(quoteWindowsArgument(r'a\"b'), r'"a\\\"b"');
      expect(quoteWindowsArgument(r'C:\中文 目录\测试.ps1'), r'"C:\中文 目录\测试.ps1"');
      expect(quoteWindowsArgument('x&y'), 'x&y');

      expect(
        () => quoteWindowsArgument('bad\u0000arg'),
        throwsArgumentError,
      );
      expect(
        () => buildWindowsCommandLine('bad\u0000exe', const []),
        throwsArgumentError,
      );

      expect(
        buildWindowsCommandLine(
          r'C:\Program Files\App\tool.exe',
          const ['-File', r'C:\a & b\', ''],
        ),
        r'"C:\Program Files\App\tool.exe" -File "C:\a & b\\" ""',
      );
    });

    test('launchHidden runs PowerShell 5.1 script with spaces and & in path', () async {
      if (!Platform.isWindows) return;

      final root = await Directory.systemTemp.createTemp('agy_ps_hidden_');
      addTearDown(() async {
        if (await root.exists()) await root.delete(recursive: true);
      });

      final specialDir = Directory(p.join(root.path, 'upd & test'))
        ..createSync(recursive: true);
      final ps1 = File(p.join(specialDir.path, 'probe script.ps1'));
      final out = File(p.join(specialDir.path, 'marker out.txt'));
      final script = r'''
param([Parameter(Mandatory = $true)][string]$Out)
Start-Sleep -Milliseconds 600
[IO.File]::WriteAllText($Out, "OK:${PID}:$Out")
''';
      await ps1.writeAsBytes(utf8.encode('\uFEFF$script'), flush: true);

      final launched = WindowsDetachedLauncher.launchHidden(
        AppUpdateInstaller.resolveWindowsPowerShellPath(),
        [
          '-NoProfile',
          '-ExecutionPolicy',
          'Bypass',
          '-WindowStyle',
          'Hidden',
          '-File',
          ps1.path,
          '-Out',
          out.path,
        ],
      );
      addTearDown(launched.closeHandle);

      expect(launched.pid, greaterThan(0));
      expect(launched.isAlive, isTrue);

      final deadline = DateTime.now().add(const Duration(seconds: 8));
      int? exitCode;
      while (DateTime.now().isBefore(deadline)) {
        exitCode = launched.exitCodeIfExited();
        if (exitCode != null) break;
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      expect(exitCode, 0);
      expect(await out.exists(), isTrue);
      final marker = await out.readAsString();
      expect(marker, startsWith('OK:${launched.pid}:'));
      expect(marker, endsWith(out.path));

      // Idempotent close
      launched.closeHandle();
      launched.closeHandle();
      expect(launched.exitCodeIfExited(), isNull);
    });

    test('launchHidden executes windowsUpdaterScript after target PID exits', () async {
      if (!Platform.isWindows) return;

      final root = await Directory.systemTemp.createTemp('agy_upd_e2e_');
      addTearDown(() async {
        if (await root.exists()) await root.delete(recursive: true);
      });

      final installDir = Directory(p.join(root.path, 'install'))..createSync();
      final sourceDir = Directory(p.join(root.path, 'source'))..createSync();
      for (final dir in [installDir, sourceDir]) {
        await Directory(p.join(dir.path, 'data')).create(recursive: true);
        final content = dir == sourceDir ? 'NEW' : 'OLD';
        await File(p.join(dir.path, 'mcp_hub.exe')).writeAsString(content);
        await File(p.join(dir.path, 'data', 'app.so')).writeAsString(content);
        await File(p.join(dir.path, 'settings.json')).writeAsString(content);
      }

      final scriptFile = File(p.join(root.path, 'updater.ps1'));
      await scriptFile.writeAsBytes(
        utf8.encode('\uFEFF$windowsUpdaterScript'),
        flush: true,
      );

      final dummy = await Process.start(
        'cmd',
        const ['/c', 'ping -n 2 127.0.0.1 >nul'],
      );
      addTearDown(() async {
        try {
          dummy.kill(ProcessSignal.sigkill);
        } catch (_) {}
        final logFile = File(
          p.join(
            Platform.environment['TEMP'] ?? Directory.systemTemp.path,
            'mcp_hub_updater_${dummy.pid}.log',
          ),
        );
        if (await logFile.exists()) {
          await logFile.delete();
        }
      });

      const publishedAt = '2026-12-28T10:00:00Z';
      final installExe = File(p.join(installDir.path, 'mcp_hub.exe'));
      final launched = WindowsDetachedLauncher.launchHidden(
        AppUpdateInstaller.resolveWindowsPowerShellPath(),
        [
          '-NoProfile',
          '-ExecutionPolicy',
          'Bypass',
          '-WindowStyle',
          'Hidden',
          '-File',
          scriptFile.path,
          '-InstallDir',
          installDir.path,
          '-SourceDir',
          sourceDir.path,
          '-ExePath',
          installExe.path,
          '-TargetPid',
          '${dummy.pid}',
          '-PublishedAt',
          publishedAt,
          '-SkipLaunch',
        ],
      );
      addTearDown(launched.closeHandle);

      expect(launched.pid, greaterThan(0));
      expect(launched.isAlive, isTrue);

      await dummy.exitCode.timeout(const Duration(seconds: 6));

      final deadline = DateTime.now().add(const Duration(seconds: 15));
      int? exitCode;
      while (DateTime.now().isBefore(deadline)) {
        exitCode = launched.exitCodeIfExited();
        if (exitCode != null) break;
        await Future<void>.delayed(const Duration(milliseconds: 150));
      }

      expect(exitCode, 0);
      expect(await installExe.readAsString(), 'NEW');
      expect(
        await File(p.join(installDir.path, 'data', 'app.so')).readAsString(),
        'NEW',
      );
      expect(
        await File(p.join(installDir.path, 'settings.json')).readAsString(),
        'OLD',
      );
      expect(
        await File(p.join(installDir.path, '.hub-installed-at')).readAsString(),
        publishedAt,
      );
      expect(await scriptFile.exists(), isFalse);
    });
  });
}

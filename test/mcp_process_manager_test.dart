import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mcp_dart/mcp_dart.dart';
import 'package:mcp_hub/common/app_locale.dart';
import 'package:mcp_hub/common/process_runner.dart';
import 'package:mcp_hub/models/mcp_server_entry.dart';
import 'package:mcp_hub/models/mcp_transport.dart';
import 'package:mcp_hub/services/hub_mcp_host.dart';
import 'package:mcp_hub/services/mcp_process_manager.dart';
import 'package:mcp_hub/services/mcp_repo_service.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await AppLocale.setLanguage(AppLanguage.zh);
  });
  test('失效 cwd 时回退到存在的本地目录', () async {
    final directory = await Directory.systemTemp.createTemp('mcp-hub-test-');
    addTearDown(() => directory.delete(recursive: true));
    final server = McpServerEntry(
      id: 'everything',
      name: 'Everything',
      transport: McpTransport.stdio,
      command: 'npx',
      cwd: '${directory.path}-missing',
      localPath: directory.path,
    );

    expect(
      await McpProcessManager().resolveWorkingDirectory(server),
      directory.path,
    );
  });

  test('cwd 与本地目录均不存在时不传工作目录', () async {
    const server = McpServerEntry(
      id: 'missing',
      name: 'Missing',
      transport: McpTransport.stdio,
      command: 'npx',
      cwd: 'Z:/not-a-real-mcp-directory',
      localPath: 'Z:/not-a-real-local-directory',
    );

    expect(await McpProcessManager().resolveWorkingDirectory(server), isNull);
  });

  test('deleteDirectoryResilient 能删除包含只读文件的目录', () async {
    final directory = await Directory.systemTemp.createTemp('mcp-hub-ro-');
    final nested = File(p.join(directory.path, '.git', 'objects', 'pack.idx'));
    await nested.parent.create(recursive: true);
    await nested.writeAsString('readonly-content');
    if (Platform.isWindows) {
      await Process.run('attrib', ['+R', nested.path]);
    }

    await McpRepoService.deleteDirectoryResilient(directory);
    expect(await directory.exists(), isFalse);
  });

  test('stop 能取消在途 start 且 removeState 清理状态', () async {
    final manager = McpProcessManager();
    addTearDown(manager.stopAll);
    const server = McpServerEntry(
      id: 'ephemeral-proc',
      name: 'Ephemeral',
      transport: McpTransport.stdio,
      command: 'dart',
      args: ['--version'],
    );

    final startFuture = manager.start(server);
    await manager.stop(server.id);
    await startFuture;

    expect(manager.stateFor(server.id).status, McpProcessStatus.stopped);
    await manager.removeState(server.id);
    expect(manager.stateFor(server.id).status, McpProcessStatus.stopped);
  });

  test('P0-08 ProcessRunner.runWithTimeout 超时后真实终止子进程树', () async {
    final exe = Platform.isWindows ? 'powershell.exe' : 'sleep';
    final args = Platform.isWindows
        ? ['-NoProfile', '-NonInteractive', '-Command', 'Start-Sleep -Seconds 30']
        : ['30'];

    await expectLater(
      ProcessRunner.runWithTimeout(
        exe,
        args,
        timeout: const Duration(milliseconds: 300),
      ),
      throwsA(isA<TimeoutException>()),
    );

    if (Platform.isWindows) {
      final temp = await Directory.systemTemp.createTemp('proc_timeout_pid_');
      addTearDown(() => temp.delete(recursive: true));
      final pidFile = File(p.join(temp.path, 'child.pid'));
      await expectLater(
        ProcessRunner.runWithTimeout(
          'powershell.exe',
          [
            '-NoProfile',
            '-NonInteractive',
            '-Command',
            '\$PID | Set-Content -LiteralPath "${pidFile.path}"; Start-Sleep -Seconds 30',
          ],
          timeout: const Duration(milliseconds: 600),
        ),
        throwsA(isA<TimeoutException>()),
      );
      if (await pidFile.exists()) {
        final pidText = (await pidFile.readAsString()).trim();
        final taskCheck = await Process.run('tasklist', [
          '/FI',
          'PID eq $pidText',
          '/NH',
        ]);
        expect(taskCheck.stdout.toString(), isNot(contains(' $pidText ')));
      }
    }
  });

  test('P0-08 McpProcessManager 启动/停止长驻进程并拦截 Windows 批处理注入参数', () async {
    final manager = McpProcessManager();
    addTearDown(manager.stopAll);

    final longLived = McpServerEntry(
      id: 'long-lived',
      name: 'Long',
      transport: McpTransport.stdio,
      command: Platform.isWindows ? 'powershell.exe' : 'sleep',
      args: Platform.isWindows
          ? ['-NoProfile', '-NonInteractive', '-Command', 'Start-Sleep -Seconds 30']
          : ['30'],
    );
    final started = await manager.start(longLived);
    expect(started.status, McpProcessStatus.running);
    expect(started.pid, isNotNull);

    await manager.stop(longLived.id);
    expect(manager.stateFor(longLived.id).status, McpProcessStatus.stopped);

    if (Platform.isWindows) {
      final temp = await Directory.systemTemp.createTemp('proc_inj_guard_');
      addTearDown(() => temp.delete(recursive: true));
      final marker = File(p.join(temp.path, 'pwned.txt'));
      final bat = File(p.join(temp.path, 'echo_shim.cmd'))
        ..writeAsStringSync('@echo off\r\necho %1\r\n');

      final blocked = await manager.start(
        McpServerEntry(
          id: 'inj-bat',
          name: 'Inj',
          transport: McpTransport.stdio,
          command: bat.path,
          args: ['ok & echo pwn > "${marker.path}"'],
        ),
      );
      expect(blocked.status, McpProcessStatus.error);
      expect(blocked.lastError, contains('Shell 元字符'));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(marker.existsSync(), isFalse);

      for (final badArg in ['hello"world', 'expand!VAR!']) {
        final res = await manager.start(
          McpServerEntry(
            id: 'inj-meta',
            name: 'InjMeta',
            transport: McpTransport.stdio,
            command: bat.path,
            args: [badArg],
          ),
        );
        expect(res.status, McpProcessStatus.error);
        expect(res.lastError, contains('Shell 元字符'));
      }

      final badExe = File(p.join(temp.path, 'foo&calc.cmd'))
        ..writeAsStringSync('@echo off\r\necho hi\r\n');
      final blockedExe = await manager.start(
        McpServerEntry(
          id: 'inj-exe',
          name: 'InjExe',
          transport: McpTransport.stdio,
          command: badExe.path,
        ),
      );
      expect(blockedExe.status, McpProcessStatus.error);
      expect(blockedExe.lastError, contains('Shell 元字符'));

      await AppLocale.setLanguage(AppLanguage.en);
      final blockedEn = await manager.start(
        McpServerEntry(
          id: 'inj-bat-en',
          name: 'InjEn',
          transport: McpTransport.stdio,
          command: bat.path,
          args: ['ok & echo pwn'],
        ),
      );
      expect(blockedEn.status, McpProcessStatus.error);
      expect(blockedEn.lastError, contains('shell metacharacters'));
    }
  });

  test('P0-08 BoundedInMemoryEventStore 限制流数量与单流事件数量', () async {
    final store = BoundedInMemoryEventStore(
      maxStreams: 2,
      maxEventsPerStream: 3,
    );
    const msg = JsonRpcNotification(method: 'test/ping');
    final ids = <String>[];
    for (var i = 0; i < 5; i++) {
      ids.add(await store.storeEvent('s1', msg));
    }
    expect(store.eventCountFor('s1'), 3);

    final replayed = <String>[];
    await store.replayEventsAfter(
      ids[2],
      send: (eventId, _) async => replayed.add(eventId),
    );
    expect(replayed, [ids[3], ids[4]]);

    await store.storeEvent('s2', msg);
    await store.storeEvent('s3', msg);
    expect(store.streamCount, 2);
    expect(store.eventCountFor('s1'), 0);
  });
}

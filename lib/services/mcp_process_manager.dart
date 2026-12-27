import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show visibleForTesting;

import '../common/app_locale.dart';
import '../common/process_runner.dart';
import '../models/mcp_server_entry.dart';
import 'windows_job_object.dart';

enum McpProcessStatus { stopped, starting, running, error }

class McpProcessState {
  const McpProcessState({
    required this.status,
    this.pid,
    this.lastError,
    this.recentOutput = const [],
  });

  final McpProcessStatus status;
  final int? pid;
  final String? lastError;
  final List<String> recentOutput;
}

typedef McpProcessStateCallback = void Function();

/// Hub 拉起的 MCP 进程的最小进程管理器。
class McpProcessManager {
  McpProcessManager({
    this.onStateChanged,
    @visibleForTesting WindowsJobObject? jobObject,
  }) {
    _jobObject = jobObject;
  }

  static const int maxOutputLines = 200;

  McpProcessStateCallback? onStateChanged;

  WindowsJobObject? _jobObject;
  bool _disposed = false;
  final Map<String, Process> _processes = {};
  final Map<String, McpProcessState> _states = {};
  final Map<String, ListQueue<String>> _outputs = {};
  final Map<String, List<StreamSubscription<String>>> _outputSubs = {};
  final Map<String, int> _opEpoch = {};
  final Map<String, Future<void>> _terminating = {};

  @visibleForTesting
  WindowsJobObject? get jobObjectForTest => _jobObject;

  void _assignToJobObject(int pid) {
    if (!Platform.isWindows || _disposed) return;
    (_jobObject ??= WindowsJobObject.create()).assignPid(pid);
  }

  Future<void> _terminateTracked(String id, Process process) {
    final prev = _terminating[id];
    final future = prev == null
        ? _terminateProcess(process)
        : prev.catchError((_) {}).then((_) => _terminateProcess(process));
    _terminating[id] = future;
    future.whenComplete(() {
      if (identical(_terminating[id], future)) {
        _terminating.remove(id);
      }
    });
    return future;
  }

  int _bumpEpoch(String id) => _opEpoch[id] = (_opEpoch[id] ?? 0) + 1;

  void _notifyStateChanged() => onStateChanged?.call();

  McpProcessState stateFor(String id) =>
      _states[id] ?? const McpProcessState(status: McpProcessStatus.stopped);

  /// 返回指定 MCP 最近最多 [maxOutputLines] 行 stdout/stderr 输出的只读快照。
  List<String> outputLinesFor(String id) {
    final queue = _outputs[id];
    if (queue == null || queue.isEmpty) return const <String>[];
    return List<String>.unmodifiable(queue);
  }

  void _appendOutputLine(String id, String tag, String line) {
    final queue = _outputs.putIfAbsent(id, ListQueue<String>.new);
    if (queue.length >= maxOutputLines) {
      queue.removeFirst();
    }
    queue.addLast('[$tag] $line');
  }

  Future<void> _cancelOutputSubscriptions(String id) async {
    final subs = _outputSubs.remove(id);
    if (subs == null || subs.isEmpty) return;
    await Future.wait(subs.map((s) => s.cancel().catchError((_) {})));
  }

  Completer<void> _attachOutputStream(
    String id,
    int epoch,
    Stream<List<int>> stream,
    String tag,
  ) {
    final done = Completer<void>();
    final lines = const Utf8Decoder(
      allowMalformed: true,
    ).bind(stream).transform(const LineSplitter());
    late final StreamSubscription<String> sub;
    sub = lines.listen(
      (line) {
        if (_opEpoch[id] != epoch) return;
        _appendOutputLine(id, tag, line);
      },
      onError: (_) {
        if (!done.isCompleted) done.complete();
      },
      onDone: () {
        if (!done.isCompleted) done.complete();
      },
      cancelOnError: false,
    );
    _outputSubs.putIfAbsent(id, () => <StreamSubscription<String>>[]).add(sub);
    return done;
  }

  /// 只使用真实存在的目录，避免 Windows 因失效 cwd 报找不到路径。
  Future<String?> resolveWorkingDirectory(McpServerEntry server) async {
    for (final candidate in [server.cwd, server.localPath]) {
      if (candidate == null || candidate.trim().isEmpty) continue;
      if (await Directory(candidate).exists()) return candidate;
    }
    return null;
  }

  Future<void> _terminateProcess(Process process) =>
      ProcessRunner.terminateProcessTree(process);

  Future<McpProcessState> start(McpServerEntry server) async {
    final command = server.command;
    if (command == null || command.trim().isEmpty) {
      final state = McpProcessState(
        status: McpProcessStatus.error,
        lastError: tr('缺少启动命令', 'Start command is missing'),
        recentOutput: outputLinesFor(server.id),
      );
      _states[server.id] = state;
      _notifyStateChanged();
      return state;
    }

    final epoch = _bumpEpoch(server.id);
    await _cancelOutputSubscriptions(server.id);
    final existing = _processes.remove(server.id);
    if (existing != null) {
      await _terminateTracked(server.id, existing);
    } else if (_terminating[server.id] != null) {
      await _terminating[server.id];
    }
    if (_opEpoch[server.id] != epoch) {
      return stateFor(server.id);
    }
    _outputs[server.id] = ListQueue<String>();
    _states[server.id] = const McpProcessState(
      status: McpProcessStatus.starting,
    );
    _notifyStateChanged();

    try {
      final workingDirectory = await resolveWorkingDirectory(server);
      if (_opEpoch[server.id] != epoch) {
        return stateFor(server.id);
      }
      final env = {...Platform.environment, ...server.env};
      final validationError = ProcessRunner.validateCommandArgs(
        command,
        server.args,
      );
      if (validationError != null) {
        final state = McpProcessState(
          status: McpProcessStatus.error,
          lastError: validationError,
          recentOutput: outputLinesFor(server.id),
        );
        _states[server.id] = state;
        _notifyStateChanged();
        return state;
      }

      var executable = command;
      var runInShell = false;
      if (Platform.isWindows) {
        final resolved = await ProcessRunner.resolveWindowsExecutableAsync(
          command,
          environment: env,
        );
        if (_opEpoch[server.id] != epoch) {
          return stateFor(server.id);
        }
        if (resolved != null) {
          executable = resolved;
          runInShell = ProcessRunner.isWindowsBatchFile(resolved);
        } else if (ProcessRunner.isWindowsBatchFile(command)) {
          runInShell = true;
        }
        if (runInShell &&
            (ProcessRunner.hasWindowsShellMetacharacters([executable]) ||
                ProcessRunner.hasWindowsShellMetacharacters(server.args))) {
          final state = McpProcessState(
            status: McpProcessStatus.error,
            lastError: tr(
              '已拦截批处理命令或参数中的不安全 Shell 元字符',
              'Blocked unsafe shell metacharacters in batch command or arguments',
            ),
            recentOutput: outputLinesFor(server.id),
          );
          _states[server.id] = state;
          _notifyStateChanged();
          return state;
        }
      }

      final process = await Process.start(
        executable,
        server.args,
        workingDirectory: workingDirectory,
        environment: env,
        runInShell: runInShell,
      );
      if (_opEpoch[server.id] != epoch || _disposed) {
        unawaited(process.stdout.drain<void>().catchError((_) {}));
        unawaited(process.stderr.drain<void>().catchError((_) {}));
        await _terminateTracked(server.id, process);
        return stateFor(server.id);
      }
      _assignToJobObject(process.pid);
      final stdoutDone = _attachOutputStream(
        server.id,
        epoch,
        process.stdout,
        'stdout',
      );
      final stderrDone = _attachOutputStream(
        server.id,
        epoch,
        process.stderr,
        'stderr',
      );
      _processes[server.id] = process;
      final state = McpProcessState(
        status: McpProcessStatus.running,
        pid: process.pid,
        recentOutput: outputLinesFor(server.id),
      );
      _states[server.id] = state;
      _notifyStateChanged();
      unawaited(
        process.exitCode.then((code) async {
          await Future.wait([
            stdoutDone.future,
            stderrDone.future,
          ]).timeout(const Duration(milliseconds: 500), onTimeout: () => []);
          if (_processes[server.id] == process && _opEpoch[server.id] == epoch) {
            _processes.remove(server.id);
            final subs = _outputSubs.remove(server.id);
            if (subs != null) {
              for (final sub in subs) {
                unawaited(sub.cancel().catchError((_) {}));
              }
            }
            _states[server.id] = McpProcessState(
              status: code == 0
                  ? McpProcessStatus.stopped
                  : McpProcessStatus.error,
              lastError: code == 0
                  ? null
                  : tr(
                      '进程异常退出，退出码 $code',
                      'Process exited with code $code',
                    ),
              recentOutput: outputLinesFor(server.id),
            );
            _notifyStateChanged();
          }
        }),
      );
      return state;
    } catch (error) {
      if (_opEpoch[server.id] != epoch) {
        return stateFor(server.id);
      }
      final state = McpProcessState(
        status: McpProcessStatus.error,
        lastError: '$error',
        recentOutput: outputLinesFor(server.id),
      );
      _states[server.id] = state;
      _notifyStateChanged();
      return state;
    }
  }

  Future<void> stop(String id) async {
    final epoch = _bumpEpoch(id);
    await _cancelOutputSubscriptions(id);
    final process = _processes.remove(id);
    if (process != null) {
      await _terminateTracked(id, process);
    } else if (_terminating[id] != null) {
      await _terminating[id];
    }
    if (_opEpoch[id] != epoch) return;
    _states[id] = McpProcessState(
      status: McpProcessStatus.stopped,
      recentOutput: outputLinesFor(id),
    );
    _notifyStateChanged();
  }

  Future<void> removeState(String id) async {
    await stop(id);
    _states.remove(id);
    _outputs.remove(id);
    _opEpoch.remove(id);
    _notifyStateChanged();
  }

  Future<void> stopAll() async {
    final ids = {
      ..._processes.keys,
      for (final entry in _states.entries)
        if (entry.value.status == McpProcessStatus.starting ||
            entry.value.status == McpProcessStatus.running)
          entry.key,
    };
    await Future.wait(ids.map(stop));
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    await stopAll();
    _jobObject?.close();
    _jobObject = null;
  }
}

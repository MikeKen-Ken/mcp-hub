import 'dart:async';
import 'dart:io';

import '../common/process_runner.dart';
import '../models/mcp_server_entry.dart';

enum McpProcessStatus { stopped, starting, running, error }

class McpProcessState {
  const McpProcessState({required this.status, this.pid, this.lastError});

  final McpProcessStatus status;
  final int? pid;
  final String? lastError;
}

typedef McpProcessStateCallback = void Function();

/// Hub 拉起的 MCP 进程的最小进程管理器。
class McpProcessManager {
  McpProcessManager({this.onStateChanged});

  McpProcessStateCallback? onStateChanged;

  final Map<String, Process> _processes = {};
  final Map<String, McpProcessState> _states = {};
  final Map<String, int> _opEpoch = {};
  final Map<String, Future<void>> _terminating = {};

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
      final state = const McpProcessState(
        status: McpProcessStatus.error,
        lastError: 'Start command is missing',
      );
      _states[server.id] = state;
      _notifyStateChanged();
      return state;
    }

    final epoch = _bumpEpoch(server.id);
    final existing = _processes.remove(server.id);
    if (existing != null) {
      await _terminateTracked(server.id, existing);
    } else if (_terminating[server.id] != null) {
      await _terminating[server.id];
    }
    if (_opEpoch[server.id] != epoch) {
      return stateFor(server.id);
    }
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
        );
        _states[server.id] = state;
        _notifyStateChanged();
        return state;
      }

      var executable = command;
      var runInShell = false;
      if (Platform.isWindows) {
        final resolved = ProcessRunner.resolveWindowsExecutable(
          command,
          environment: env,
        );
        if (resolved != null) {
          executable = resolved;
          runInShell = ProcessRunner.isWindowsBatchFile(resolved);
        } else if (ProcessRunner.isWindowsBatchFile(command)) {
          runInShell = true;
        }
        if (runInShell &&
            (ProcessRunner.hasWindowsShellMetacharacters([executable]) ||
                ProcessRunner.hasWindowsShellMetacharacters(server.args))) {
          const state = McpProcessState(
            status: McpProcessStatus.error,
            lastError:
                'Blocked unsafe shell metacharacters in batch command or arguments',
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
      // 持续排空子进程输出管道，避免日志写满 OS 缓冲区后阻塞子进程。
      unawaited(process.stdout.drain<void>().catchError((_) {}));
      unawaited(process.stderr.drain<void>().catchError((_) {}));
      if (_opEpoch[server.id] != epoch) {
        await _terminateTracked(server.id, process);
        return stateFor(server.id);
      }
      _processes[server.id] = process;
      final state = McpProcessState(
        status: McpProcessStatus.running,
        pid: process.pid,
      );
      _states[server.id] = state;
      _notifyStateChanged();
      unawaited(
        process.exitCode.then((code) {
          if (_processes[server.id] == process) {
            _processes.remove(server.id);
            _states[server.id] = McpProcessState(
              status: McpProcessStatus.stopped,
              lastError: code == 0 ? null : 'Process exited with code $code',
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
      );
      _states[server.id] = state;
      _notifyStateChanged();
      return state;
    }
  }

  Future<void> stop(String id) async {
    final epoch = _bumpEpoch(id);
    final process = _processes.remove(id);
    if (process != null) {
      await _terminateTracked(id, process);
    } else if (_terminating[id] != null) {
      await _terminating[id];
    }
    if (_opEpoch[id] != epoch) return;
    _states[id] = const McpProcessState(status: McpProcessStatus.stopped);
    _notifyStateChanged();
  }

  Future<void> removeState(String id) async {
    await stop(id);
    _states.remove(id);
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
}

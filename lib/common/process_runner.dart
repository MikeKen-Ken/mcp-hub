import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

/// Cross-platform subprocess helpers with OS process-tree termination on timeout
/// and safe Windows executable resolution.
abstract final class ProcessRunner {
  static final RegExp _windowsShellMeta = RegExp(r'[&|<>^%"!\r\n\x00]');
  static final RegExp _controlNewlinesOrNul = RegExp(r'[\r\n\x00]');

  /// Terminates [process] and its descendant tree where supported.
  static Future<void> terminateProcessTree(Process process) async {
    if (Platform.isWindows) {
      try {
        await Process.run('taskkill', [
          '/PID',
          '${process.pid}',
          '/T',
          '/F',
        ]).timeout(const Duration(seconds: 3));
      } catch (_) {}
      process.kill();
      try {
        await process.exitCode.timeout(const Duration(seconds: 3));
      } catch (_) {}
      return;
    }

    process.kill(ProcessSignal.sigterm);
    try {
      await process.exitCode.timeout(const Duration(seconds: 2));
      return;
    } on TimeoutException {
      process.kill(ProcessSignal.sigkill);
    } catch (_) {
      return;
    }
    try {
      await process.exitCode.timeout(const Duration(seconds: 2));
    } catch (_) {}
  }

  /// Starts [executable], captures UTF-8 stdout/stderr, and kills the entire
  /// process tree if [timeout] elapses before exit.
  static Future<({int exitCode, String stdout, String stderr})> runWithTimeout(
    String executable,
    List<String> arguments, {
    String? workingDirectory,
    Map<String, String>? environment,
    bool runInShell = false,
    required Duration timeout,
  }) async {
    final process = await Process.start(
      executable,
      arguments,
      workingDirectory: workingDirectory,
      environment: environment,
      runInShell: runInShell,
    );
    const decoder = Utf8Decoder(allowMalformed: true);
    final stdoutFuture = process.stdout
        .transform(decoder)
        .join()
        .catchError((_) => '');
    final stderrFuture = process.stderr
        .transform(decoder)
        .join()
        .catchError((_) => '');

    final int exitCode;
    try {
      exitCode = await process.exitCode.timeout(timeout);
    } on TimeoutException {
      await terminateProcessTree(process);
      await Future.wait([
        stdoutFuture.timeout(
          const Duration(seconds: 1),
          onTimeout: () => '',
        ),
        stderrFuture.timeout(
          const Duration(seconds: 1),
          onTimeout: () => '',
        ),
      ]);
      rethrow;
    }

    final outputs = await Future.wait([
      stdoutFuture.timeout(const Duration(seconds: 2), onTimeout: () => ''),
      stderrFuture.timeout(const Duration(seconds: 2), onTimeout: () => ''),
    ]);
    return (exitCode: exitCode, stdout: outputs[0], stderr: outputs[1]);
  }

  /// Rejects NUL/CR/LF characters in command or arguments.
  static String? validateCommandArgs(String command, List<String> args) {
    if (_controlNewlinesOrNul.hasMatch(command)) {
      return 'Command contains forbidden control characters';
    }
    for (final arg in args) {
      if (_controlNewlinesOrNul.hasMatch(arg)) {
        return 'Argument contains forbidden control characters';
      }
    }
    return null;
  }

  /// Returns `true` when any argument contains Windows `cmd.exe` metacharacters.
  static bool hasWindowsShellMetacharacters(Iterable<String> args) {
    for (final arg in args) {
      if (_windowsShellMeta.hasMatch(arg)) return true;
    }
    return false;
  }

  /// Resolves [command] on Windows via PATH + PATHEXT, preferring `.exe`/`.com`
  /// over `.cmd`/`.bat` shims so direct execution can bypass `cmd.exe`.
  static String? resolveWindowsExecutable(
    String command, {
    Map<String, String>? environment,
  }) {
    final trimmed = command.trim();
    if (trimmed.isEmpty) return null;
    final env = environment ?? Platform.environment;

    bool hasPathSep(String value) =>
        value.contains('\\') || value.contains('/') || value.contains(':');

    String? envValue(String name) {
      final target = name.toLowerCase();
      for (final entry in env.entries) {
        if (entry.key.toLowerCase() == target) return entry.value;
      }
      return null;
    }

    String? findWithExtensions(String basePath) {
      final ext = p.extension(basePath).toLowerCase();
      if (ext.isNotEmpty) {
        return File(basePath).existsSync() ? basePath : null;
      }
      final preferred = const ['.exe', '.com'];
      final pathExtRaw = envValue('PATHEXT') ?? '.COM;.EXE;.BAT;.CMD';
      final fromEnv = pathExtRaw
          .split(';')
          .map((e) => e.trim().toLowerCase())
          .where((e) => e.isNotEmpty && e.startsWith('.'))
          .toList();
      final ordered = <String>[
        ...preferred,
        for (final e in fromEnv)
          if (!preferred.contains(e)) e,
        for (final e in const ['.cmd', '.bat'])
          if (!fromEnv.contains(e)) e,
      ];
      for (final suffix in ordered) {
        final candidate = '$basePath$suffix';
        if (File(candidate).existsSync()) return candidate;
      }
      return File(basePath).existsSync() ? basePath : null;
    }

    if (hasPathSep(trimmed)) {
      return findWithExtensions(trimmed);
    }

    final rawPath = envValue('PATH') ?? '';
    for (final dir in rawPath.split(';')) {
      final cleaned = dir.trim().replaceAll('"', '');
      if (cleaned.isEmpty) continue;
      final hit = findWithExtensions(p.join(cleaned, trimmed));
      if (hit != null) return hit;
    }
    return null;
  }

  /// Returns `true` if [executablePath] is a Windows batch script shim.
  static bool isWindowsBatchFile(String executablePath) {
    final ext = p.extension(executablePath).toLowerCase();
    return ext == '.cmd' || ext == '.bat';
  }
}

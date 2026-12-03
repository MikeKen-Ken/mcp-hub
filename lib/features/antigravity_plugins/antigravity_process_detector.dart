import 'dart:io';

import 'package:path/path.dart' as p;

import '../../common/app_locale.dart';

/// Snapshot of whether Antigravity IDE is currently running on this host.
class AntigravityRuntimeStatus {
  const AntigravityRuntimeStatus({
    required this.isRunning,
    this.pids = const [],
    this.executablePath,
  });

  final bool isRunning;
  final List<int> pids;
  final String? executablePath;
}

/// Detects Antigravity IDE processes and orchestrates graceful exit & relaunch.
class AntigravityProcessDetector {
  const AntigravityProcessDetector({
    this.detectFn,
    this.requestGracefulCloseFn,
    this.launchFn,
    this.pollInterval = const Duration(milliseconds: 400),
    this.closeTimeout = const Duration(seconds: 8),
  });

  const AntigravityProcessDetector.desktopDefault()
    : detectFn = null,
      requestGracefulCloseFn = null,
      launchFn = null,
      pollInterval = const Duration(milliseconds: 400),
      closeTimeout = const Duration(seconds: 8);

  /// Isolated detector that always reports Antigravity as stopped (for tests).
  factory AntigravityProcessDetector.neverRunning() =>
      AntigravityProcessDetector(
        detectFn: () async => const AntigravityRuntimeStatus(isRunning: false),
      );

  final Future<AntigravityRuntimeStatus> Function()? detectFn;
  final Future<bool> Function()? requestGracefulCloseFn;
  final Future<bool> Function(String executablePath)? launchFn;
  final Duration pollInterval;
  final Duration closeTimeout;

  Future<AntigravityRuntimeStatus> detect() async {
    final override = detectFn;
    if (override != null) return override();
    return _defaultDetect();
  }

  Future<bool> requestGracefulClose() async {
    final override = requestGracefulCloseFn;
    if (override != null) return override();
    return _defaultRequestGracefulClose();
  }

  Future<bool> waitForExit() async {
    final deadline = DateTime.now().add(closeTimeout);
    while (true) {
      final status = await detect();
      if (!status.isRunning) return true;
      if (DateTime.now().isAfter(deadline)) return false;
      await Future<void>.delayed(pollInterval);
    }
  }

  Future<bool> launch(String executablePath) async {
    final override = launchFn;
    if (override != null) return override(executablePath);
    return _defaultLaunch(executablePath);
  }

  /// Gracefully closes Antigravity (if running), runs [applyWhileStopped], then relaunches.
  Future<({bool ok, String message, bool relaunched})> restartAround(
    Future<({bool ok, String message})> Function() applyWhileStopped,
  ) async {
    final initial = await detect();
    final wasRunning = initial.isRunning;
    final exePath = initial.executablePath ?? _resolveDefaultExePath();

    if (wasRunning) {
      await requestGracefulClose();
      final exited = await waitForExit();
      if (!exited) {
        return (
          ok: false,
          relaunched: false,
          message: tr(
            'Antigravity 未在 ${closeTimeout.inSeconds} 秒内退出（可能存在未保存窗口或弹窗），已取消写入；请手动关闭 Antigravity 后重试',
            'Antigravity did not exit within ${closeTimeout.inSeconds}s (unsaved prompt or modal open). Cancelled write; please close it manually and retry.',
          ),
        );
      }
    }

    final applyRes = await applyWhileStopped();
    var relaunched = false;
    if (wasRunning && exePath != null && exePath.isNotEmpty) {
      relaunched = await launch(exePath);
    }

    final suffix = !wasRunning
        ? ''
        : (relaunched
              ? tr('（已自动重启 Antigravity）', ' (Antigravity relaunched)')
              : tr(
                  '（未能自动拉起 Antigravity，请手动打开）',
                  ' (could not auto-relaunch Antigravity; please open it manually)',
                ));
    return (
      ok: applyRes.ok,
      relaunched: relaunched,
      message: '${applyRes.message}$suffix',
    );
  }

  static Future<AntigravityRuntimeStatus> _defaultDetect() async {
    try {
      if (Platform.isWindows) {
        final res = await Process.run(
          'tasklist',
          const ['/FI', 'IMAGENAME eq Antigravity.exe', '/FO', 'CSV', '/NH'],
          runInShell: false,
        );
        if (res.exitCode != 0) {
          return AntigravityRuntimeStatus(
            isRunning: false,
            executablePath: _resolveDefaultExePath(),
          );
        }
        final pids = parseWindowsTasklistPids('${res.stdout}');
        return AntigravityRuntimeStatus(
          isRunning: pids.isNotEmpty,
          pids: pids,
          executablePath: _resolveDefaultExePath(),
        );
      }

      if (Platform.isMacOS || Platform.isLinux) {
        final res = await Process.run('pgrep', const ['-x', 'Antigravity']);
        if (res.exitCode != 0) {
          return const AntigravityRuntimeStatus(isRunning: false);
        }
        final pids = <int>[];
        for (final line in '${res.stdout}'.split(RegExp(r'\r?\n'))) {
          final parsed = int.tryParse(line.trim());
          if (parsed != null) pids.add(parsed);
        }
        return AntigravityRuntimeStatus(
          isRunning: pids.isNotEmpty,
          pids: pids,
        );
      }
    } catch (_) {
      // Best-effort probe; fall back to stopped on unsupported/restricted shells.
    }
    return const AntigravityRuntimeStatus(isRunning: false);
  }

  /// Parses `tasklist /FO CSV /NH` lines matching `Antigravity.exe`.
  static List<int> parseWindowsTasklistPids(String csvOutput) {
    final pids = <int>[];
    for (final rawLine in csvOutput.split(RegExp(r'\r?\n'))) {
      final line = rawLine.trim();
      if (line.isEmpty || !line.startsWith('"')) continue;
      final fields = _splitCsvRow(line);
      if (fields.length < 2) continue;
      if (fields[0].trim().toLowerCase() != 'antigravity.exe') continue;
      final pid = int.tryParse(fields[1].trim());
      if (pid != null) pids.add(pid);
    }
    return pids;
  }

  static List<String> _splitCsvRow(String line) {
    final out = <String>[];
    final current = StringBuffer();
    var inQuotes = false;
    for (var i = 0; i < line.length; i++) {
      final ch = line[i];
      if (ch == '"') {
        inQuotes = !inQuotes;
      } else if (ch == ',' && !inQuotes) {
        out.add(current.toString());
        current.clear();
      } else {
        current.write(ch);
      }
    }
    out.add(current.toString());
    return out;
  }

  static String? _resolveDefaultExePath() {
    if (!Platform.isWindows) return null;
    final localAppData = Platform.environment['LOCALAPPDATA'];
    if (localAppData == null || localAppData.isEmpty) return null;
    final candidate = p.join(
      localAppData,
      'Programs',
      'antigravity',
      'Antigravity.exe',
    );
    return File(candidate).existsSync() ? candidate : null;
  }

  static Future<bool> _defaultRequestGracefulClose() async {
    try {
      if (Platform.isWindows) {
        final res = await Process.run(
          'taskkill',
          const ['/IM', 'Antigravity.exe'],
          runInShell: false,
        );
        return res.exitCode == 0;
      }
      if (Platform.isMacOS) {
        final res = await Process.run('osascript', const [
          '-e',
          'tell application "Antigravity" to quit',
        ]);
        return res.exitCode == 0;
      }
      if (Platform.isLinux) {
        final res = await Process.run('pkill', const ['-TERM', 'Antigravity']);
        return res.exitCode == 0;
      }
    } catch (_) {
      return false;
    }
    return false;
  }

  static Future<bool> _defaultLaunch(String executablePath) async {
    try {
      if (!await File(executablePath).exists()) return false;
      await Process.start(
        executablePath,
        const [],
        mode: ProcessStartMode.detached,
      );
      return true;
    } catch (_) {
      return false;
    }
  }
}

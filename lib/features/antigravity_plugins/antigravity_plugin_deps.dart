import 'dart:async';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../../common/app_locale.dart';
import '../../common/process_runner.dart';

typedef PluginCommandRunner =
    Future<({int exitCode, String stderr})> Function(
      String executable,
      List<String> arguments,
      String workingDirectory,
    );

/// Installs production npm dependencies for deployed Antigravity plugins when
/// `package.json` is present and `node_modules` is missing.
class AntigravityPluginDeps {
  const AntigravityPluginDeps({this.runner});

  final PluginCommandRunner? runner;

  Future<({bool ran, bool ok, String message})> ensureDependenciesInstalled(
    String pluginDir,
  ) async {
    final pkgFile = File(p.join(pluginDir, 'package.json'));
    if (!await pkgFile.exists()) {
      return (ran: false, ok: true, message: '');
    }
    final modulesDir = Directory(p.join(pluginDir, 'node_modules'));
    if (await modulesDir.exists()) {
      return (ran: false, ok: true, message: '');
    }

    final exe = Platform.isWindows ? 'npm.cmd' : 'npm';
    const args = [
      'install',
      '--omit=dev',
      '--no-audit',
      '--no-fund',
      '--ignore-scripts',
    ];
    try {
      final result = await (runner ?? _defaultRun)(exe, args, pluginDir);
      if (result.exitCode == 0) {
        return (
          ran: true,
          ok: true,
          message: tr(
            '${p.basename(pluginDir)} 依赖已安装',
            'Installed dependencies for ${p.basename(pluginDir)}',
          ),
        );
      }
      final err = result.stderr.trim();
      return (
        ran: true,
        ok: false,
        message: tr(
          '${p.basename(pluginDir)} npm install 失败（exit=${result.exitCode}${err.isEmpty ? '' : ': $err'}）',
          'npm install failed for ${p.basename(pluginDir)} (exit=${result.exitCode}${err.isEmpty ? '' : ': $err'})',
        ),
      );
    } catch (error) {
      return (
        ran: true,
        ok: false,
        message: tr(
          '${p.basename(pluginDir)} 安装依赖出错：$error',
          'Failed to install dependencies for ${p.basename(pluginDir)}: $error',
        ),
      );
    }
  }

  static Future<({int exitCode, String stderr})> _defaultRun(
    String executable,
    List<String> arguments,
    String workingDirectory,
  ) async {
    final res = await ProcessRunner.runWithTimeout(
      executable,
      arguments,
      workingDirectory: workingDirectory,
      runInShell: Platform.isWindows,
      timeout: const Duration(minutes: 3),
    );
    return (exitCode: res.exitCode, stderr: res.stderr);
  }
}

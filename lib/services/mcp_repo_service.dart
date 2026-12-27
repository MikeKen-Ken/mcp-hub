import 'dart:async';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../common/app_locale.dart';
import '../common/process_runner.dart';
import 'mcp_paths.dart';
import 'mcp_repo_post_pull.dart';
import 'repo_name.dart';

class McpRepoCloneResult {
  const McpRepoCloneResult({
    required this.ok,
    required this.message,
    this.localPath,
  });

  final bool ok;
  final String message;
  final String? localPath;
}

/// Clone MCP source repos into `~/.mcp-hub/servers/<id>`.
class McpRepoService {
  static Map<String, String> get _gitEnv => {
    ...Platform.environment,
    'GIT_TERMINAL_PROMPT': '0',
    'GCM_INTERACTIVE': 'never',
  };
  Future<McpRepoCloneResult> clone({
    required String id,
    required String repoUrl,
  }) async {
    if (!RepoName.isValidServerId(id)) {
      return McpRepoCloneResult(
        ok: false,
        message: tr('非法的 MCP ID：$id', 'Invalid MCP ID: $id'),
      );
    }
    final trimmedUrl = repoUrl.trim();
    if (!RepoName.isValidRepoUrl(trimmedUrl)) {
      return McpRepoCloneResult(
        ok: false,
        message: tr(
          '不受支持的仓库地址：$repoUrl',
          'Unsupported repository URL: $repoUrl',
        ),
      );
    }
    final root = McpPaths.serversRoot;
    if (root == null) {
      return McpRepoCloneResult(
        ok: false,
        message: tr(
          '当前平台不支持本地仓库管理',
          'Local repository management is not supported on this platform',
        ),
      );
    }

    final target = p.join(root, id);
    if (!_isUnderServersRoot(target)) {
      return McpRepoCloneResult(
        ok: false,
        message: tr(
          '目标路径超出 Hub servers 根目录：$target',
          'Target path escapes Hub servers root: $target',
        ),
      );
    }
    if (await FileSystemEntity.isLink(root) ||
        await FileSystemEntity.isLink(target)) {
      return McpRepoCloneResult(
        ok: false,
        message: tr(
          '目标路径包含符号链接：$target',
          'Target path contains a symbolic link: $target',
        ),
      );
    }
    final dir = Directory(target);
    if (await Directory(p.join(target, '.git')).exists()) {
      return McpRepoCloneResult(
        ok: true,
        message: tr('目录已存在，跳过克隆', 'Directory already exists; clone skipped'),
        localPath: target,
      );
    }

    await Directory(root).create(recursive: true);
    final stagingPath =
        '$target.cloning_${DateTime.now().microsecondsSinceEpoch}';
    final stagingDir = Directory(stagingPath);
    final ({int exitCode, String stdout, String stderr}) result;
    try {
      result = await _runGit(
        ['clone', '--', trimmedUrl, stagingPath],
        timeout: const Duration(minutes: 3),
      );
    } on TimeoutException {
      await _cleanupDirQuietly(stagingDir);
      return McpRepoCloneResult(
        ok: false,
        message: tr('git clone 超时（3 分钟）', 'git clone timed out (3 min)'),
      );
    } on ProcessException catch (error) {
      await _cleanupDirQuietly(stagingDir);
      return McpRepoCloneResult(
        ok: false,
        message: tr('git clone 启动失败：$error', 'Failed to start git clone: $error'),
      );
    }
    if (result.exitCode != 0) {
      await _cleanupDirQuietly(stagingDir);
      final err = result.stderr.trim();
      return McpRepoCloneResult(
        ok: false,
        message: err.isEmpty
            ? tr(
                'git clone 失败 (exit ${result.exitCode})',
                'git clone failed (code ${result.exitCode})',
              )
            : err,
      );
    }
    try {
      if (await dir.exists()) {
        final hasEntries = !await dir.list(followLinks: false).isEmpty;
        if (hasEntries) {
          await _cleanupDirQuietly(stagingDir);
          return McpRepoCloneResult(
            ok: false,
            message: tr(
              '目标目录已存在非空内容且不是 Git 仓库：$target',
              'Target directory already contains non-Git files: $target',
            ),
          );
        }
        await deleteDirectoryResilient(dir);
      }
      await stagingDir.rename(target);
    } catch (error) {
      await _cleanupDirQuietly(stagingDir);
      return McpRepoCloneResult(
        ok: false,
        message: tr('克隆目录落盘失败：$error', 'Failed to finalize clone directory: $error'),
      );
    }
    return McpRepoCloneResult(
      ok: true,
      message: tr('已克隆到 $target', 'Cloned to $target'),
      localPath: target,
    );
  }

  /// 是否为 Hub `servers` 目录下的 Git 检出（可安全 pull / 删除）。
  Future<bool> isHubGitCheckout(String? localPath) async {
    if (localPath == null || localPath.trim().isEmpty) return false;
    if (!_isUnderServersRoot(localPath)) return false;
    return await Directory(p.join(localPath, '.git')).exists();
  }

  bool _isUnderServersRoot(String localPath) {
    final root = McpPaths.serversRoot;
    if (root == null) return false;
    final canonicalRoot = p.canonicalize(root);
    final canonicalPath = p.canonicalize(localPath);
    return p.isWithin(canonicalRoot, canonicalPath);
  }

  /// `git pull --ff-only` in an existing checkout.
  Future<McpRepoCloneResult> pull({required String localPath}) async {
    final dir = Directory(localPath);
    if (!await dir.exists()) {
      return McpRepoCloneResult(
        ok: false,
        message: tr('本地目录不存在：$localPath', 'Local directory does not exist: $localPath'),
      );
    }
    if (!await isHubGitCheckout(localPath)) {
      return McpRepoCloneResult(
        ok: false,
        localPath: localPath,
        message: tr(
          '不是 Hub 管理的 Git 仓库，无法更新',
          'This is not a Hub-managed Git repository; it cannot be updated',
        ),
      );
    }
    final ({int exitCode, String stdout, String stderr}) result;
    try {
      result = await _runGit(
        ['pull', '--ff-only'],
        workingDirectory: localPath,
        timeout: const Duration(minutes: 3),
      );
    } on TimeoutException {
      return McpRepoCloneResult(
        ok: false,
        localPath: localPath,
        message: tr('git pull 超时（3 分钟）', 'git pull timed out (3 min)'),
      );
    } on ProcessException catch (error) {
      return McpRepoCloneResult(
        ok: false,
        localPath: localPath,
        message: tr('git pull 启动失败：$error', 'Failed to start git pull: $error'),
      );
    }
    if (result.exitCode != 0) {
      final err = result.stderr.trim();
      final out = result.stdout.trim();
      final detail = err.isNotEmpty ? err : out;
      return McpRepoCloneResult(
        ok: false,
        localPath: localPath,
        message: detail.isEmpty
            ? tr(
                'git pull 失败 (exit ${result.exitCode})',
                'git pull failed (code ${result.exitCode})',
              )
            : tr('git pull 失败：$detail', 'git pull failed: $detail'),
      );
    }
    final out = result.stdout.trim();
    if (out.isEmpty ||
        out.contains('Already up to date') ||
        out.contains('Already up-to-date')) {
      return McpRepoCloneResult(
        ok: true,
        localPath: localPath,
        message: tr('已是最新', 'Already up to date'),
      );
    }
    return McpRepoCloneResult(
      ok: true,
      localPath: localPath,
      message: tr('已更新；$out', 'Updated; $out'),
    );
  }

  /// `git pull` 后按项目类型执行 npm 构建 / uv sync 等。
  Future<McpRepoCloneResult> updateCheckout({required String localPath}) async {
    final pullResult = await pull(localPath: localPath);
    if (!pullResult.ok) return pullResult;

    final postPull = await McpRepoPostPull.apply(localPath: localPath);
    if (!postPull.ok) {
      return McpRepoCloneResult(
        ok: false,
        localPath: localPath,
        message: _joinMessages([pullResult.message, postPull.message]),
      );
    }

    return McpRepoCloneResult(
      ok: true,
      localPath: localPath,
      message: _joinMessages([pullResult.message, postPull.message]),
    );
  }

  static String joinMessages(List<String> parts) {
    return parts.where((p) => p.trim().isNotEmpty).join('；');
  }

  static String _joinMessages(List<String> parts) => joinMessages(parts);

  /// 删除 Hub 管理的本地 clone（仅允许 `serversRoot` 下的子目录）。
  Future<McpRepoCloneResult> deleteLocal({required String localPath}) async {
    final root = McpPaths.serversRoot;
    if (root == null) {
      return McpRepoCloneResult(
        ok: false,
        message: tr(
          '当前平台不支持本地仓库管理',
          'Local repository management is not supported on this platform',
        ),
      );
    }

    if (!_isUnderServersRoot(localPath)) {
      return McpRepoCloneResult(
        ok: true,
        localPath: p.normalize(localPath),
        message: tr(
          '路径不在 Hub servers 目录下，跳过删除本地目录',
          'Path is outside Hub servers; local directory deletion skipped',
        ),
      );
    }
    final normalizedPath = p.normalize(localPath);

    final dir = Directory(normalizedPath);
    if (!await dir.exists()) {
      return McpRepoCloneResult(
        ok: true,
        localPath: normalizedPath,
        message: tr(
          '本地目录不存在，跳过删除',
          'Local directory does not exist; deletion skipped',
        ),
      );
    }

    try {
      await deleteDirectoryResilient(dir);
      return McpRepoCloneResult(
        ok: true,
        localPath: normalizedPath,
        message: tr('已删除本地目录 $normalizedPath', 'Deleted local directory $normalizedPath'),
      );
    } catch (error) {
      return McpRepoCloneResult(
        ok: false,
        localPath: normalizedPath,
        message: tr('删除本地目录失败：$error', 'Failed to delete local directory: $error'),
      );
    }
  }

  /// 健壮删除目录：在 Windows 上处理 Git 只读文件与进程刚退出后的短暂句柄锁。
  static Future<void> deleteDirectoryResilient(Directory dir) async {
    const retryDelays = [
      Duration(milliseconds: 200),
      Duration(milliseconds: 400),
      Duration(milliseconds: 800),
    ];

    for (var attempt = 0; ; attempt++) {
      if (!await dir.exists()) return;
      try {
        await dir.delete(recursive: true);
        return;
      } on FileSystemException {
        if (attempt >= retryDelays.length) rethrow;
        if (Platform.isWindows) {
          await _clearWindowsReadOnlyAttributes(dir.path);
        }
        await Future<void>.delayed(retryDelays[attempt]);
      }
    }
  }

  static Future<({int exitCode, String stdout, String stderr})> _runGit(
    List<String> args, {
    String? workingDirectory,
    required Duration timeout,
  }) async {
    try {
      return await ProcessRunner.runWithTimeout(
        'git',
        args,
        workingDirectory: workingDirectory,
        environment: _gitEnv,
        runInShell: false,
        timeout: timeout,
      );
    } on ProcessException {
      if (!Platform.isWindows) rethrow;
      final resolved = ProcessRunner.resolveWindowsExecutable(
        'git',
        environment: _gitEnv,
      );
      if (resolved == null) rethrow;
      final isBatch = ProcessRunner.isWindowsBatchFile(resolved);
      if (isBatch &&
          (ProcessRunner.hasWindowsShellMetacharacters([resolved]) ||
              ProcessRunner.hasWindowsShellMetacharacters(args))) {
        throw ProcessException(
          resolved,
          args,
          'Refused to pass shell metacharacters to batch git shim',
        );
      }
      return ProcessRunner.runWithTimeout(
        resolved,
        args,
        workingDirectory: workingDirectory,
        environment: _gitEnv,
        runInShell: isBatch,
        timeout: timeout,
      );
    }
  }

  static Future<void> _cleanupDirQuietly(Directory dir) async {
    try {
      if (await dir.exists()) {
        await deleteDirectoryResilient(dir);
      }
    } catch (_) {}
  }

  static Future<void> _clearWindowsReadOnlyAttributes(String dirPath) async {
    try {
      await ProcessRunner.runWithTimeout(
        'attrib',
        ['-R', '-S', '-H', '/S', '/D', p.join(dirPath, '*')],
        timeout: const Duration(seconds: 15),
      );
    } catch (_) {}
    try {
      await ProcessRunner.runWithTimeout(
        'attrib',
        ['-R', '-S', '-H', dirPath],
        timeout: const Duration(seconds: 15),
      );
    } catch (_) {}
  }
}

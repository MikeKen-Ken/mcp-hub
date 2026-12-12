import 'dart:io';

import 'package:path/path.dart' as p;

import '../../common/app_locale.dart';
import '../../common/resilient_file_ops.dart';

/// Byte-level file diff plan between a source directory and target directory.
class FileDiffPlan {
  const FileDiffPlan({
    this.toWrite = const [],
    this.toDelete = const [],
    this.unchangedCount = 0,
  });

  static const empty = FileDiffPlan();

  /// Relative POSIX paths to create or overwrite from source.
  final List<String> toWrite;

  /// Relative POSIX paths present in target (non-excluded) and absent in source.
  final List<String> toDelete;

  /// Number of files already identical byte-for-byte in target.
  final int unchangedCount;

  bool get hasChanges => toWrite.isNotEmpty || toDelete.isNotEmpty;
  int get changeCount => toWrite.length + toDelete.length;
}

/// Summary of applying a [FileDiffPlan] with per-file failure diagnostics.
class DiffApplyReport {
  const DiffApplyReport({
    this.writtenFiles = 0,
    this.deletedFiles = 0,
    this.unchangedFiles = 0,
    this.failures = const [],
  });

  final int writtenFiles;
  final int deletedFiles;
  final int unchangedFiles;
  final List<String> failures;

  bool get ok => failures.isEmpty;
  int get appliedFiles => writtenFiles + deletedFiles;
}

/// Item deferred until Antigravity exits or user triggers a graceful restart.
class AntigravityPendingItem {
  const AntigravityPendingItem({
    required this.id,
    required this.label,
    required this.reason,
    this.changeCount = 0,
  });

  final String id;
  final String label;
  final String reason;
  final int changeCount;
}

/// Incremental diff engine, hot/cold classifier, and failure-reason formatter.
abstract final class AntigravityDiffSync {
  static const Set<String> _binarySuffixes = {
    '.exe',
    '.dll',
    '.node',
    '.so',
    '.dylib',
  };

  /// Returns `true` when applying [sourcePluginDir] touches persistent processes
  /// (Sidecar workers, MCP servers, or native binaries) and cannot hot-reload.
  static Future<bool> isColdPlugin({
    required String sourcePluginDir,
    required String targetPluginDir,
    required FileDiffPlan diff,
  }) async {
    for (final dirPath in [sourcePluginDir, targetPluginDir]) {
      if (await Directory(p.join(dirPath, 'sidecars')).exists()) return true;
      if (await File(p.join(dirPath, 'mcp_config.json')).exists()) return true;
    }
    for (final rel in [...diff.toWrite, ...diff.toDelete]) {
      final lower = rel.toLowerCase();
      for (final suffix in _binarySuffixes) {
        if (lower.endsWith(suffix)) return true;
      }
    }
    return false;
  }

  /// Returns `true` when [pluginDirPath] contains persistent process entries
  /// (`sidecars/`, `mcp_config.json`, or native binaries).
  static Future<bool> isColdPluginDirectory(String pluginDirPath) async {
    final dir = Directory(pluginDirPath);
    if (!await dir.exists()) return false;
    if (await Directory(p.join(pluginDirPath, 'sidecars')).exists()) return true;
    if (await File(p.join(pluginDirPath, 'mcp_config.json')).exists()) return true;
    try {
      await for (final entity in dir.list(recursive: true, followLinks: false)) {
        if (entity is! File) continue;
        final lower = entity.path.toLowerCase();
        for (final suffix in _binarySuffixes) {
          if (lower.endsWith(suffix)) return true;
        }
      }
    } catch (_) {
      return true;
    }
    return false;
  }

  /// Computes byte-level differences between [sourceDir] and [targetDir].
  static Future<FileDiffPlan> computeDirectoryDiff({
    required String sourceDir,
    required String targetDir,
    required bool Function(List<String> relParts, {required bool isDirectory})
    isExcluded,
  }) async {
    final src = Directory(sourceDir);
    final dst = Directory(targetDir);
    final srcFiles = await _collectIncludedFiles(src, isExcluded);
    final dstFiles = await _collectIncludedFiles(dst, isExcluded);

    final toWrite = <String>[];
    var unchanged = 0;

    final sortedSrcKeys = srcFiles.keys.toList()..sort();
    for (final rel in sortedSrcKeys) {
      final srcFile = srcFiles[rel]!;
      final dstFile = dstFiles[rel];
      if (dstFile == null || !await _filesEqual(srcFile, dstFile)) {
        toWrite.add(rel);
      } else {
        unchanged += 1;
      }
    }

    final toDelete = <String>[
      for (final rel in dstFiles.keys)
        if (!srcFiles.containsKey(rel)) rel,
    ]..sort();

    return FileDiffPlan(
      toWrite: toWrite,
      toDelete: toDelete,
      unchangedCount: unchanged,
    );
  }

  /// Applies [plan] per file, capturing every lock/permission error instead of
  /// aborting blindly so the user gets exact per-file diagnostics.
  static Future<DiffApplyReport> applyDirectoryDiff({
    required String sourceDir,
    required String targetDir,
    required FileDiffPlan plan,
    required String itemLabel,
    required bool antigravityRunning,
    Future<void> Function(File src, File dst)? copyFileFn,
    Future<void> Function(File dst)? deleteFileFn,
  }) async {
    if (!plan.hasChanges) {
      return DiffApplyReport(unchangedFiles: plan.unchangedCount);
    }

    final copyImpl =
        copyFileFn ??
        ((File s, File d) => ResilientFileOps.withLockRetry(
          () => s.copy(d.path),
          delaysMs: ResilientFileOps.fastLockRetryDelaysMs,
        ));
    final deleteImpl =
        deleteFileFn ??
        ((File d) => ResilientFileOps.withLockRetry(
          () => d.delete(),
          delaysMs: ResilientFileOps.fastLockRetryDelaysMs,
        ));
    var written = 0;
    var deleted = 0;
    final failures = <String>[];

    for (final rel in plan.toWrite) {
      final parts = rel.split('/');
      final srcFile = File(p.joinAll([sourceDir, ...parts]));
      final dstFile = File(p.joinAll([targetDir, ...parts]));
      try {
        await dstFile.parent.create(recursive: true);
        await copyImpl(srcFile, dstFile);
        written += 1;
      } catch (error) {
        failures.add(
          describeApplyError(
            error,
            itemLabel: itemLabel,
            relativePath: rel,
            antigravityRunning: antigravityRunning,
          ),
        );
      }
    }

    final touchedParentDirs = <String>{};
    for (final rel in plan.toDelete) {
      final parts = rel.split('/');
      final dstFile = File(p.joinAll([targetDir, ...parts]));
      try {
        if (await dstFile.exists()) {
          await deleteImpl(dstFile);
          deleted += 1;
        }
        if (parts.length > 1) {
          touchedParentDirs.add(
            p.joinAll([targetDir, ...parts.sublist(0, parts.length - 1)]),
          );
        }
      } catch (error) {
        failures.add(
          describeApplyError(
            error,
            itemLabel: itemLabel,
            relativePath: rel,
            antigravityRunning: antigravityRunning,
          ),
        );
      }
    }

    // Best-effort cleanup of empty directories left behind by deleted files.
    final sortedDirs = touchedParentDirs.toList()
      ..sort((a, b) => b.length.compareTo(a.length));
    for (final dirPath in sortedDirs) {
      await _deleteEmptyAncestors(dirPath, stopAt: targetDir);
    }

    return DiffApplyReport(
      writtenFiles: written,
      deletedFiles: deleted,
      unchangedFiles: plan.unchangedCount,
      failures: failures,
    );
  }

  /// Translates OS file-system exceptions into actionable diagnostics.
  static String describeApplyError(
    Object error, {
    required String itemLabel,
    required String relativePath,
    required bool antigravityRunning,
  }) {
    final targetName = relativePath.isEmpty
        ? itemLabel
        : '$itemLabel/$relativePath';

    if (error is FileSystemException) {
      final code = error.osError?.errorCode;
      if (code == 32 || code == 33) {
        final procHint = antigravityRunning
            ? tr(
                '，检测到 Antigravity 正在运行（Sidecar / MCP 进程锁住文件）',
                ', Antigravity is running (Sidecar/MCP process holds file lock)',
              )
            : tr(
                '，可能有残留的 node / 插件进程锁住文件',
                ', a leftover node/plugin process may still hold a lock',
              );
        return tr(
          '$targetName 写入失败：文件被进程占用（Win32 error $code）$procHint',
          '$targetName failed: file in use (Win32 error $code)$procHint',
        );
      }
      if (code == 5 || error is PathAccessException) {
        final accessHint = antigravityRunning
            ? tr('Antigravity 运行中占用文件或文件为只读', 'Antigravity holds the file or it is read-only')
            : tr('文件可能被其他进程占用、为只读属性或权限不足', 'file may be locked, read-only, or lack permissions');
        return tr(
          '$targetName 拒绝访问（error ${code ?? 'EACCES'}）：$accessHint',
          '$targetName access denied (error ${code ?? 'EACCES'}): $accessHint',
        );
      }
      if (code == 145) {
        return tr(
          '$targetName 目录非空无法删除（Win32 error 145）：目录内仍有运行中占用文件',
          '$targetName directory not empty (Win32 error 145): active files remain inside',
        );
      }
      if (code == 2 || code == 3 || error is PathNotFoundException) {
        return tr(
          '$targetName 路径不存在或路径过长（error ${code ?? 'ENOENT'}）',
          '$targetName path not found or too long (error ${code ?? 'ENOENT'})',
        );
      }
      final osMsg = error.osError?.message ?? error.message;
      return tr(
        '$targetName 失败（error ${code ?? 'IO'}）：$osMsg',
        '$targetName failed (error ${code ?? 'IO'}): $osMsg',
      );
    }

    return tr(
      '$targetName 失败（${error.runtimeType}）：$error',
      '$targetName failed (${error.runtimeType}): $error',
    );
  }

  static Future<Map<String, File>> _collectIncludedFiles(
    Directory root,
    bool Function(List<String> relParts, {required bool isDirectory})
    isExcluded,
  ) async {
    final files = <String, File>{};
    if (!await root.exists()) return files;
    await for (final entity in root.list(recursive: true, followLinks: false)) {
      if (entity is! File) continue;
      final relParts = p.split(p.relative(entity.path, from: root.path));
      if (isExcluded(relParts, isDirectory: false)) continue;
      files[p.posix.joinAll(relParts)] = entity;
    }
    return files;
  }

  static Future<bool> _filesEqual(File a, File b) async {
    final lenA = await a.length();
    final lenB = await b.length();
    if (lenA != lenB) return false;
    if (lenA == 0) return true;

    final bytesA = await a.readAsBytes();
    final bytesB = await b.readAsBytes();
    if (bytesA.length != bytesB.length) return false;
    for (var i = 0; i < bytesA.length; i++) {
      if (bytesA[i] != bytesB[i]) return false;
    }
    return true;
  }

  static Future<void> _deleteEmptyAncestors(
    String startDir, {
    required String stopAt,
  }) async {
    var current = p.normalize(startDir);
    final root = p.normalize(stopAt);
    while (current != root && p.isWithin(root, current)) {
      final dir = Directory(current);
      try {
        if (!await dir.exists()) break;
        if (!await dir.list(followLinks: false).isEmpty) break;
        await dir.delete();
      } catch (_) {
        break;
      }
      current = p.dirname(current);
    }
  }
}

import 'dart:io';
import 'dart:isolate';

import 'package:path/path.dart' as p;

import '../../common/app_locale.dart';
import '../../common/pruned_dir_walker.dart';
import '../../common/resilient_file_ops.dart';
import '../../common/sync_pack_filter.dart';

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
  static Future<bool> isColdPluginDirectory(String pluginDirPath) =>
      Isolate.run(() => _isColdPluginDirectorySync(pluginDirPath));

  /// Computes byte-level differences and cold/hot classification for an
  /// Antigravity plugin directory in a single background isolate pass.
  static Future<({FileDiffPlan diff, bool isCold})>
  computePluginDirectoryDiffAndCold({
    required String sourceDir,
    required String targetDir,
    bool useSyncIgnore = true,
  }) => Isolate.run(
    () => _computePluginDiffAndColdSync(
      sourceDir: sourceDir,
      targetDir: targetDir,
      useSyncIgnore: useSyncIgnore,
    ),
  );

  /// Scans [pluginsDir] in a background isolate for extra plugins absent from
  /// [cachedDirNames], returning their display metadata and cold/hot flag in
  /// one pass (avoiding a second directory walk).
  static Future<
    List<({String dirName, String title, String path, bool isCold})>
  >
  scanExtraPluginsAndCold({
    required String pluginsDir,
    required Set<String> cachedDirNames,
    required Map<String, String> titlesByDir,
  }) {
    final cachedList = cachedDirNames.toList(growable: false);
    final titlesCopy = Map<String, String>.from(titlesByDir);
    return Isolate.run(
      () => _scanExtraPluginsAndColdSync(
        pluginsDir: pluginsDir,
        cachedDirNames: cachedList.toSet(),
        titlesByDir: titlesCopy,
      ),
    );
  }

  /// Computes byte-level differences between [sourceDir] and [targetDir].
  static Future<FileDiffPlan> computeDirectoryDiff({
    required String sourceDir,
    required String targetDir,
    required bool Function(List<String> relParts, {required bool isDirectory})
    isExcluded,
    bool useSyncIgnore = false,
  }) async {
    try {
      return await Isolate.run(
        () => _computeDirectoryDiffSync(
          sourceDir: sourceDir,
          targetDir: targetDir,
          isExcluded: isExcluded,
          useSyncIgnore: useSyncIgnore,
        ),
      );
    } on ArgumentError {
      final src = Directory(sourceDir);
      final dst = Directory(targetDir);
      final srcFiles = await _collectIncludedFiles(
        src,
        isExcluded,
        useSyncIgnore: useSyncIgnore,
        extraIgnoreRoot: useSyncIgnore ? dst : null,
      );
      final dstFiles = await _collectIncludedFiles(
        dst,
        isExcluded,
        useSyncIgnore: useSyncIgnore,
        extraIgnoreRoot: useSyncIgnore ? src : null,
      );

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
        ((File s, File d) async {
          await ResilientFileOps.assertNoSymlinkBetween(
            rootDir: targetDir,
            targetPath: d.path,
          );
          await ResilientFileOps.copyFileAtomic(
            s,
            d,
            delaysMs: ResilientFileOps.fastLockRetryDelaysMs,
          );
        });
    final deleteImpl =
        deleteFileFn ??
        ((File d) async {
          await ResilientFileOps.assertNoSymlinkBetween(
            rootDir: targetDir,
            targetPath: d.path,
          );
          await ResilientFileOps.deleteEntityResilient(
            d,
            delaysMs: ResilientFileOps.fastLockRetryDelaysMs,
          );
        });
    var written = 0;
    var deleted = 0;
    final failures = <String>[];

    for (final rel in plan.toWrite) {
      final parts = rel.split('/');
      final srcFile = File(p.joinAll([sourceDir, ...parts]));
      final dstFile = File(p.joinAll([targetDir, ...parts]));
      try {
        await ResilientFileOps.assertNoSymlinkBetween(
          rootDir: targetDir,
          targetPath: dstFile.path,
        );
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
    isExcluded, {
    bool useSyncIgnore = false,
    Directory? extraIgnoreRoot,
  }) async {
    final files = <String, File>{};
    if (!await root.exists()) return files;
    final initialScope = useSyncIgnore
        ? await _enterCombinedScope(
            const SyncIgnoreScope.empty(),
            primaryDir: root,
            extraDir: extraIgnoreRoot,
            relPosix: '',
          )
        : const SyncIgnoreScope.empty();
    await _walkIncludedFiles(
      dir: root,
      relParts: const [],
      isExcluded: isExcluded,
      useSyncIgnore: useSyncIgnore,
      extraIgnoreRoot: extraIgnoreRoot,
      scope: initialScope,
      files: files,
    );
    return files;
  }

  static Future<SyncIgnoreScope> _enterCombinedScope(
    SyncIgnoreScope base, {
    required Directory primaryDir,
    Directory? extraDir,
    required String relPosix,
  }) async {
    var next = base;
    if (extraDir != null && await extraDir.exists()) {
      final extraScope = await const SyncIgnoreScope.empty().enterDirectory(
        extraDir,
        relPosix,
      );
      next = next.mergeWith(extraScope);
    }
    return next.enterDirectory(primaryDir, relPosix);
  }

  static Future<void> _walkIncludedFiles({
    required Directory dir,
    required List<String> relParts,
    required bool Function(List<String> relParts, {required bool isDirectory})
    isExcluded,
    required bool useSyncIgnore,
    required Directory? extraIgnoreRoot,
    required SyncIgnoreScope scope,
    required Map<String, File> files,
  }) async {
    await for (final entity in dir.list(followLinks: false)) {
      if (entity is Link) continue;
      final name = p.basename(entity.path);
      final nextParts = [...relParts, name];
      final relPosix = p.posix.joinAll(nextParts);

      if (entity is Directory) {
        if (isExcluded(nextParts, isDirectory: true)) continue;
        if (useSyncIgnore && scope.matches(relPosix, isDirectory: true)) {
          continue;
        }
        final extraDir = extraIgnoreRoot == null
            ? null
            : Directory(p.joinAll([extraIgnoreRoot.path, ...nextParts]));
        final nextScope = useSyncIgnore
            ? await _enterCombinedScope(
                scope,
                primaryDir: entity,
                extraDir: extraDir,
                relPosix: relPosix,
              )
            : scope;
        await _walkIncludedFiles(
          dir: entity,
          relParts: nextParts,
          isExcluded: isExcluded,
          useSyncIgnore: useSyncIgnore,
          extraIgnoreRoot: extraIgnoreRoot,
          scope: nextScope,
          files: files,
        );
      } else if (entity is File) {
        final allowSyncIgnore =
            useSyncIgnore && SyncPackFilter.isAllowedDotEntry(name);
        if (!allowSyncIgnore) {
          if (isExcluded(nextParts, isDirectory: false)) continue;
          if (useSyncIgnore && scope.matches(relPosix, isDirectory: false)) {
            continue;
          }
        }
        files[relPosix] = entity;
      }
    }
  }

  static Future<bool> _filesEqual(File a, File b) =>
      ResilientFileOps.filesEqual(a, b);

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

bool _isColdPluginDirectorySync(String pluginDirPath) {
  final dir = Directory(pluginDirPath);
  if (!dir.existsSync()) return false;
  if (Directory(p.join(pluginDirPath, 'sidecars')).existsSync()) return true;
  if (File(p.join(pluginDirPath, 'mcp_config.json')).existsSync()) return true;
  return PrunedDirWalker.directoryContainsBinarySync(
    dirPath: pluginDirPath,
    binarySuffixes: AntigravityDiffSync._binarySuffixes,
    useSyncPackFilter: true,
  );
}

FileDiffPlan _computeDirectoryDiffSync({
  required String sourceDir,
  required String targetDir,
  required bool Function(List<String> relParts, {required bool isDirectory})
  isExcluded,
  required bool useSyncIgnore,
}) {
  final src = Directory(sourceDir);
  final dst = Directory(targetDir);
  final srcFiles = _collectIncludedFilesSync(
    src,
    isExcluded,
    useSyncIgnore: useSyncIgnore,
    extraIgnoreRoot: useSyncIgnore ? dst : null,
  );
  final dstFiles = _collectIncludedFilesSync(
    dst,
    isExcluded,
    useSyncIgnore: useSyncIgnore,
    extraIgnoreRoot: useSyncIgnore ? src : null,
  );

  final toWrite = <String>[];
  var unchanged = 0;

  final sortedSrcKeys = srcFiles.keys.toList()..sort();
  for (final rel in sortedSrcKeys) {
    final srcFile = srcFiles[rel]!;
    final dstFile = dstFiles[rel];
    if (dstFile == null || !ResilientFileOps.filesEqualSync(srcFile, dstFile)) {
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

Map<String, File> _collectIncludedFilesSync(
  Directory root,
  bool Function(List<String> relParts, {required bool isDirectory}) isExcluded, {
  required bool useSyncIgnore,
  Directory? extraIgnoreRoot,
}) {
  final files = <String, File>{};
  if (!root.existsSync()) return files;
  final initialScope = useSyncIgnore
      ? _enterCombinedScopeSync(
          const SyncIgnoreScope.empty(),
          primaryDir: root,
          extraDir: extraIgnoreRoot,
          relPosix: '',
        )
      : const SyncIgnoreScope.empty();
  final stack = <({
    Directory dir,
    List<String> relParts,
    SyncIgnoreScope scope,
  })>[
    (dir: root, relParts: const [], scope: initialScope),
  ];

  while (stack.isNotEmpty) {
    final frame = stack.removeLast();
    final List<FileSystemEntity> children;
    try {
      children = frame.dir.listSync(followLinks: false);
    } catch (_) {
      continue;
    }
    for (final entity in children) {
      if (entity is Link) continue;
      final name = p.basename(entity.path);
      final nextParts = [...frame.relParts, name];
      final relPosix = p.posix.joinAll(nextParts);
      if (entity is Directory) {
        if (isExcluded(nextParts, isDirectory: true)) continue;
        if (useSyncIgnore && frame.scope.matches(relPosix, isDirectory: true)) {
          continue;
        }
        final extraDir = extraIgnoreRoot == null
            ? null
            : Directory(p.joinAll([extraIgnoreRoot.path, ...nextParts]));
        final nextScope = useSyncIgnore
            ? _enterCombinedScopeSync(
                frame.scope,
                primaryDir: entity,
                extraDir: extraDir,
                relPosix: relPosix,
              )
            : frame.scope;
        stack.add((dir: entity, relParts: nextParts, scope: nextScope));
      } else if (entity is File) {
        final allowSyncIgnore =
            useSyncIgnore && SyncPackFilter.isAllowedDotEntry(name);
        if (!allowSyncIgnore) {
          if (isExcluded(nextParts, isDirectory: false)) continue;
          if (useSyncIgnore &&
              frame.scope.matches(relPosix, isDirectory: false)) {
            continue;
          }
        }
        files[relPosix] = entity;
      }
    }
  }
  return files;
}

bool _isPluginBinaryPath(String pathOrRel) {
  final lower = pathOrRel.toLowerCase();
  for (final suffix in AntigravityDiffSync._binarySuffixes) {
    if (lower.endsWith(suffix)) return true;
  }
  return false;
}

({FileDiffPlan diff, bool isCold}) _computePluginDiffAndColdSync({
  required String sourceDir,
  required String targetDir,
  required bool useSyncIgnore,
}) {
  final src = Directory(sourceDir);
  final dst = Directory(targetDir);
  final srcFiles = _collectPluginFilesSync(
    src,
    useSyncIgnore: useSyncIgnore,
    extraIgnoreRoot: useSyncIgnore ? dst : null,
  );
  final dstFiles = _collectPluginFilesSync(
    dst,
    useSyncIgnore: useSyncIgnore,
    extraIgnoreRoot: useSyncIgnore ? src : null,
  );

  final toWrite = <String>[];
  var unchanged = 0;
  final sortedSrcKeys = srcFiles.keys.toList()..sort();
  for (final rel in sortedSrcKeys) {
    final srcFile = srcFiles[rel]!;
    final dstFile = dstFiles[rel];
    if (dstFile == null || !ResilientFileOps.filesEqualSync(srcFile, dstFile)) {
      toWrite.add(rel);
    } else {
      unchanged += 1;
    }
  }
  final toDelete = <String>[
    for (final rel in dstFiles.keys)
      if (!srcFiles.containsKey(rel)) rel,
  ]..sort();

  var isCold = false;
  for (final dirPath in [sourceDir, targetDir]) {
    if (Directory(p.join(dirPath, 'sidecars')).existsSync() ||
        File(p.join(dirPath, 'mcp_config.json')).existsSync()) {
      isCold = true;
      break;
    }
  }
  if (!isCold) {
    for (final rel in [...toWrite, ...toDelete]) {
      if (_isPluginBinaryPath(rel)) {
        isCold = true;
        break;
      }
    }
  }

  return (
    diff: FileDiffPlan(
      toWrite: toWrite,
      toDelete: toDelete,
      unchangedCount: unchanged,
    ),
    isCold: isCold,
  );
}

Map<String, File> _collectPluginFilesSync(
  Directory root, {
  required bool useSyncIgnore,
  Directory? extraIgnoreRoot,
}) {
  final files = <String, File>{};
  if (!root.existsSync()) return files;
  final initialScope = useSyncIgnore
      ? _enterCombinedScopeSync(
          const SyncIgnoreScope.empty(),
          primaryDir: root,
          extraDir: extraIgnoreRoot,
          relPosix: '',
        )
      : const SyncIgnoreScope.empty();
  _walkPluginFilesSync(
    dir: root,
    relParts: const [],
    useSyncIgnore: useSyncIgnore,
    extraIgnoreRoot: extraIgnoreRoot,
    scope: initialScope,
    files: files,
  );
  return files;
}

SyncIgnoreScope _enterCombinedScopeSync(
  SyncIgnoreScope base, {
  required Directory primaryDir,
  Directory? extraDir,
  required String relPosix,
}) {
  var next = base;
  if (extraDir != null && extraDir.existsSync()) {
    final extraScope = const SyncIgnoreScope.empty().enterDirectorySync(
      extraDir,
      relPosix,
    );
    next = next.mergeWith(extraScope);
  }
  return next.enterDirectorySync(primaryDir, relPosix);
}

void _walkPluginFilesSync({
  required Directory dir,
  required List<String> relParts,
  required bool useSyncIgnore,
  required Directory? extraIgnoreRoot,
  required SyncIgnoreScope scope,
  required Map<String, File> files,
}) {
  for (final entity in dir.listSync(followLinks: false)) {
    if (entity is Link) continue;
    final name = p.basename(entity.path);
    final nextParts = [...relParts, name];
    final relPosix = p.posix.joinAll(nextParts);
    if (entity is Directory) {
      if (SyncPackFilter.shouldSkipRelativePath(relPosix)) continue;
      if (useSyncIgnore && scope.matches(relPosix, isDirectory: true)) {
        continue;
      }
      final extraDir = extraIgnoreRoot == null
          ? null
          : Directory(p.joinAll([extraIgnoreRoot.path, ...nextParts]));
      final nextScope = useSyncIgnore
          ? _enterCombinedScopeSync(
              scope,
              primaryDir: entity,
              extraDir: extraDir,
              relPosix: relPosix,
            )
          : scope;
      _walkPluginFilesSync(
        dir: entity,
        relParts: nextParts,
        useSyncIgnore: useSyncIgnore,
        extraIgnoreRoot: extraIgnoreRoot,
        scope: nextScope,
        files: files,
      );
    } else if (entity is File) {
      final allowSyncIgnore =
          useSyncIgnore && SyncPackFilter.isAllowedDotEntry(name);
      if (!allowSyncIgnore) {
        if (SyncPackFilter.shouldSkipRelativePath(relPosix)) continue;
        if (useSyncIgnore && scope.matches(relPosix, isDirectory: false)) {
          continue;
        }
      }
      files[relPosix] = entity;
    }
  }
}

List<({String dirName, String title, String path, bool isCold})>
_scanExtraPluginsAndColdSync({
  required String pluginsDir,
  required Set<String> cachedDirNames,
  required Map<String, String> titlesByDir,
}) {
  final root = Directory(pluginsDir);
  if (!root.existsSync()) return const [];
  final extras =
      <({String dirName, String title, String path, bool isCold})>[];
  for (final entity in root.listSync(followLinks: false)) {
    if (entity is! Directory) continue;
    final dirName = p.basename(entity.path);
    if (dirName.startsWith('.') || cachedDirNames.contains(dirName)) continue;
    var isCold =
        Directory(p.join(entity.path, 'sidecars')).existsSync() ||
        File(p.join(entity.path, 'mcp_config.json')).existsSync();
    if (!isCold) {
      isCold = PrunedDirWalker.directoryContainsBinarySync(
        dirPath: entity.path,
        binarySuffixes: AntigravityDiffSync._binarySuffixes,
        useSyncPackFilter: true,
      );
    }
    extras.add((
      dirName: dirName,
      title: titlesByDir[dirName] ?? dirName,
      path: entity.path,
      isCold: isCold,
    ));
  }
  extras.sort(
    (a, b) => a.dirName.toLowerCase().compareTo(b.dirName.toLowerCase()),
  );
  return extras;
}

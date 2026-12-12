import 'dart:io';

import 'package:path/path.dart' as p;

import '../../common/sync_pack_filter.dart';

/// 目录复制 / 镜像结果。
class SkillFolderCopyResult {
  const SkillFolderCopyResult({
    required this.copiedFiles,
    required this.copiedDirs,
    required this.sourcePath,
    required this.targetPath,
    this.deletedEntries = 0,
    this.unchangedFiles = 0,
  });

  final int copiedFiles;
  final int copiedDirs;
  final String sourcePath;
  final String targetPath;

  /// 全量镜像时从目标删掉的多余条目数（文件或目录各计 1）。
  final int deletedEntries;

  /// 目标侧内容完全一致而跳过磁盘写入的文件数。
  final int unchangedFiles;
}

/// 把 [sourceDir] 内容合并复制到 [targetDir]（覆盖同名文件，不删除目标多余项）。
///
/// 默认跳过名称以 `.` 开头的条目（如 Codex `.system`，但保留受控的 `.syncignore`），
/// 并默认启用 [SyncPackFilter] 过滤体积大或仅本机有效的依赖目录/缓存（同时支持 `.syncignore`）。
class SkillFolderCopy {
  const SkillFolderCopy();

  Future<SkillFolderCopyResult> copyContents({
    required String sourceDir,
    required String targetDir,
    bool skipDotEntries = true,
    bool applySyncPackFilter = true,
  }) async {
    final source = Directory(sourceDir);
    if (!await source.exists()) {
      throw StateError('源目录不存在：$sourceDir');
    }

    final target = Directory(targetDir);
    await target.create(recursive: true);

    final rootScope = applySyncPackFilter
        ? await const SyncIgnoreScope.empty().enterDirectory(source, '')
        : const SyncIgnoreScope.empty();

    return _copyDir(
      source: source,
      target: target,
      relPrefix: '',
      skipDotEntries: skipDotEntries,
      applySyncPackFilter: applySyncPackFilter,
      ignoreScope: rootScope,
      rootSourcePath: source.path,
      rootTargetPath: target.path,
    );
  }

  Future<SkillFolderCopyResult> _copyDir({
    required Directory source,
    required Directory target,
    required String relPrefix,
    required bool skipDotEntries,
    required bool applySyncPackFilter,
    required SyncIgnoreScope ignoreScope,
    required String rootSourcePath,
    required String rootTargetPath,
  }) async {
    var files = 0;
    var dirs = 0;
    var unchanged = 0;

    await for (final entity in source.list(followLinks: false)) {
      if (entity is Link) continue;
      final name = p.basename(entity.path);
      final relPosix = relPrefix.isEmpty ? name : '$relPrefix/$name';

      if (entity is Directory) {
        if (skipDotEntries && name.startsWith('.')) continue;
        if (applySyncPackFilter) {
          if (SyncPackFilter.shouldSkipSegment(name)) continue;
          if (ignoreScope.matches(relPosix, isDirectory: true)) continue;
        }
        dirs += 1;
        final childTarget = Directory(p.join(target.path, name));
        await childTarget.create(recursive: true);
        final childScope = applySyncPackFilter
            ? await ignoreScope.enterDirectory(entity, relPosix)
            : ignoreScope;
        final nested = await _copyDir(
          source: entity,
          target: childTarget,
          relPrefix: relPosix,
          skipDotEntries: skipDotEntries,
          applySyncPackFilter: applySyncPackFilter,
          ignoreScope: childScope,
          rootSourcePath: rootSourcePath,
          rootTargetPath: rootTargetPath,
        );
        files += nested.copiedFiles;
        dirs += nested.copiedDirs;
        unchanged += nested.unchangedFiles;
      } else if (entity is File) {
        final allowSyncIgnore =
            applySyncPackFilter && SyncPackFilter.isAllowedDotEntry(name);
        if (skipDotEntries && name.startsWith('.') && !allowSyncIgnore) {
          continue;
        }
        if (applySyncPackFilter && !allowSyncIgnore) {
          if (SyncPackFilter.shouldSkipFileName(name)) continue;
          if (ignoreScope.matches(relPosix, isDirectory: false)) continue;
        }
        final destFile = File(p.join(target.path, name));
        final wrote = await _copyFileOverwrite(entity, destFile);
        files += 1;
        if (!wrote) unchanged += 1;
      }
    }

    return SkillFolderCopyResult(
      copiedFiles: files,
      copiedDirs: dirs,
      sourcePath: rootSourcePath,
      targetPath: rootTargetPath,
      unchangedFiles: unchanged,
    );
  }

  static bool _isTransientLockError(FileSystemException e) {
    final code = e.osError?.errorCode;
    return code == 32 || code == 33 || code == 5 || code == 145;
  }

  static Future<T> _withLockRetry<T>(
    Future<T> Function() action, {
    List<int> delaysMs = const [80, 180, 350, 700, 1200],
  }) async {
    var attempt = 0;
    while (true) {
      try {
        return await action();
      } on FileSystemException catch (e) {
        if (!_isTransientLockError(e) || attempt >= delaysMs.length) {
          rethrow;
        }
        await Future<void>.delayed(Duration(milliseconds: delaysMs[attempt]));
        attempt += 1;
      }
    }
  }

  static Future<bool> _filesEqual(File a, File b) async {
    try {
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
    } catch (_) {
      return false;
    }
  }

  Future<bool> _copyFileOverwrite(File source, File dest) async {
    final destType = await FileSystemEntity.type(
      dest.path,
      followLinks: false,
    );
    if (destType == FileSystemEntityType.file &&
        await _filesEqual(source, dest)) {
      return false;
    }
    await dest.parent.create(recursive: true);
    await _withLockRetry(() async {
      final curType = await FileSystemEntity.type(
        dest.path,
        followLinks: false,
      );
      if (curType == FileSystemEntityType.directory) {
        await _deleteEntityWithRetry(Directory(dest.path));
      } else if (curType == FileSystemEntityType.link) {
        await Link(dest.path).delete();
      }
      try {
        await source.copy(dest.path);
      } on FileSystemException catch (e) {
        if (_isTransientLockError(e)) rethrow;
        final conflictType = await FileSystemEntity.type(
          dest.path,
          followLinks: false,
        );
        if (conflictType == FileSystemEntityType.directory) {
          await _deleteEntityWithRetry(Directory(dest.path));
        } else if (conflictType == FileSystemEntityType.link) {
          await Link(dest.path).delete();
        } else if (conflictType == FileSystemEntityType.file) {
          await dest.delete();
        } else {
          rethrow;
        }
        await source.copy(dest.path);
      }
    });
    return true;
  }

  Future<void> _deleteEntityWithRetry(FileSystemEntity entity) async {
    if (entity is! Directory) {
      await _withLockRetry(() async {
        if (await entity.exists()) {
          await entity.delete();
        }
      });
      return;
    }
    try {
      await _withLockRetry(
        () async {
          if (await entity.exists()) {
            await entity.delete(recursive: true);
          }
        },
        delaysMs: const [80, 200],
      );
    } on FileSystemException catch (e) {
      if (!_isTransientLockError(e)) rethrow;
      if (!await entity.exists()) return;
      final children = await entity.list(followLinks: false).toList();
      for (final child in children) {
        if (child is Directory) continue;
        await _deleteEntityWithRetry(child);
      }
      for (final child in children) {
        if (child is Directory) {
          await _deleteEntityWithRetry(child);
        }
      }
      await _withLockRetry(() async {
        if (await entity.exists()) {
          await entity.delete();
        }
      });
    }
  }

  /// 把 [sourceDir] 全量镜像到 [targetDir]：覆盖同名，并删除目标中多余项。
  ///
  /// 默认跳过点开头条目（不复制、也不删除目标侧的 `.xxx`，受控同步的 `.syncignore` 除外），
  /// 并保护目标侧被 [SyncPackFilter] 或 `.syncignore` 过滤的本机运行时目录（如 `node_modules`、`venv`）。
  /// [preserveNames] 仅作用于本层：目标侧这些名字即使源中没有也不删除
  ///（例如 Codex Skill 包内的 `agents/`）。
  Future<SkillFolderCopyResult> mirrorContents({
    required String sourceDir,
    required String targetDir,
    bool skipDotEntries = true,
    bool applySyncPackFilter = true,
    Set<String> preserveNames = const {},
  }) async {
    final source = Directory(sourceDir);
    if (!await source.exists()) {
      await source.create(recursive: true);
    }

    final copied = await copyContents(
      sourceDir: source.path,
      targetDir: targetDir,
      skipDotEntries: skipDotEntries,
      applySyncPackFilter: applySyncPackFilter,
    );
    final rootScope = applySyncPackFilter
        ? await const SyncIgnoreScope.empty().enterDirectory(source, '')
        : const SyncIgnoreScope.empty();
    final deleted = await _deleteExtras(
      sourceDir: source.path,
      targetDir: targetDir,
      relPrefix: '',
      skipDotEntries: skipDotEntries,
      applySyncPackFilter: applySyncPackFilter,
      ignoreScope: rootScope,
      preserveNames: preserveNames,
    );
    return SkillFolderCopyResult(
      copiedFiles: copied.copiedFiles,
      copiedDirs: copied.copiedDirs,
      sourcePath: copied.sourcePath,
      targetPath: copied.targetPath,
      deletedEntries: deleted,
      unchangedFiles: copied.unchangedFiles,
    );
  }

  Future<int> _deleteExtras({
    required String sourceDir,
    required String targetDir,
    required String relPrefix,
    required bool skipDotEntries,
    required bool applySyncPackFilter,
    required SyncIgnoreScope ignoreScope,
    Set<String> preserveNames = const {},
  }) async {
    final target = Directory(targetDir);
    if (!await target.exists()) return 0;

    final sourceNames = <String>{};
    final source = Directory(sourceDir);
    if (await source.exists()) {
      await for (final entity in source.list(followLinks: false)) {
        if (entity is Link) continue;
        final name = p.basename(entity.path);
        final isDir = entity is Directory;
        final relPosix = relPrefix.isEmpty ? name : '$relPrefix/$name';
        final allowSyncIgnore =
            applySyncPackFilter &&
            !isDir &&
            SyncPackFilter.isAllowedDotEntry(name);
        if (skipDotEntries && name.startsWith('.') && !allowSyncIgnore) {
          continue;
        }
        if (applySyncPackFilter && !allowSyncIgnore) {
          if (isDir) {
            if (SyncPackFilter.shouldSkipSegment(name)) continue;
            if (ignoreScope.matches(relPosix, isDirectory: true)) continue;
          } else {
            if (SyncPackFilter.shouldSkipFileName(name)) continue;
            if (ignoreScope.matches(relPosix, isDirectory: false)) continue;
          }
        }
        sourceNames.add(name);
      }
    }

    var deleted = 0;
    await for (final entity in target.list(followLinks: false)) {
      if (entity is Link) continue;
      final name = p.basename(entity.path);
      final isDir = entity is Directory;
      final relPosix = relPrefix.isEmpty ? name : '$relPrefix/$name';
      final allowSyncIgnore =
          applySyncPackFilter &&
          !isDir &&
          SyncPackFilter.isAllowedDotEntry(name);
      if (skipDotEntries && name.startsWith('.') && !allowSyncIgnore) {
        continue;
      }
      if (applySyncPackFilter && !allowSyncIgnore) {
        if (isDir) {
          if (SyncPackFilter.shouldSkipSegment(name)) continue;
          if (ignoreScope.matches(relPosix, isDirectory: true)) continue;
        } else {
          if (SyncPackFilter.shouldSkipFileName(name)) continue;
          if (ignoreScope.matches(relPosix, isDirectory: false)) continue;
        }
      }
      if (preserveNames.contains(name)) continue;

      if (!sourceNames.contains(name)) {
        await _deleteEntityWithRetry(entity);
        deleted += 1;
        continue;
      }

      if (entity is Directory) {
        final childSource = Directory(p.join(sourceDir, name));
        final childScope = applySyncPackFilter
            ? await ignoreScope.enterDirectory(
                await childSource.exists() ? childSource : entity,
                relPosix,
              )
            : ignoreScope;
        deleted += await _deleteExtras(
          sourceDir: childSource.path,
          targetDir: entity.path,
          relPrefix: relPosix,
          skipDotEntries: skipDotEntries,
          applySyncPackFilter: applySyncPackFilter,
          ignoreScope: childScope,
        );
      }
    }
    return deleted;
  }

  /// 删除目标侧已不在源中的 Skill 包（以及根下其它非点开头多余项）。
  Future<int> removeStaleSkillPackages({
    required String sourceSkillsDir,
    required String targetSkillsDir,
  }) async {
    final targetRoot = Directory(targetSkillsDir);
    if (!await targetRoot.exists()) return 0;

    final keepNames = <String>{};
    final sourceRoot = Directory(sourceSkillsDir);
    if (await sourceRoot.exists()) {
      await for (final entity in sourceRoot.list(followLinks: false)) {
        if (entity is! Directory) continue;
        final name = p.basename(entity.path);
        if (name.startsWith('.')) continue;
        final skillMd = File(p.join(entity.path, 'SKILL.md'));
        if (await skillMd.exists()) keepNames.add(name);
      }
    }

    var removed = 0;
    await for (final entity in targetRoot.list(followLinks: false)) {
      final name = p.basename(entity.path);
      if (name.startsWith('.')) continue;
      if (keepNames.contains(name)) continue;
      await _deleteEntityWithRetry(entity);
      removed += 1;
    }
    return removed;
  }

  /// 统计目录下 Skill 包数量（含 `SKILL.md` 的直接子目录）。
  Future<int> countSkillPackages(String dirPath) async {
    final dir = Directory(dirPath);
    if (!await dir.exists()) return 0;
    var count = 0;
    await for (final entity in dir.list(followLinks: false)) {
      if (entity is! Directory) continue;
      final name = p.basename(entity.path);
      if (name.startsWith('.')) continue;
      final skillMd = File(p.join(entity.path, 'SKILL.md'));
      if (await skillMd.exists()) count += 1;
    }
    return count;
  }
}

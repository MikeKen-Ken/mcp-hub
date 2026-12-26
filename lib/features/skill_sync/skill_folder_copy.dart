import 'dart:io';
import 'dart:isolate';

import 'package:path/path.dart' as p;

import '../../common/resilient_file_ops.dart';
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
/// 大量文件遍历、比对与删除全部在后台 `Isolate.run` 中完成，避免卡顿 UI 主线程。
class SkillFolderCopy {
  const SkillFolderCopy();

  Future<SkillFolderCopyResult> copyContents({
    required String sourceDir,
    required String targetDir,
    bool skipDotEntries = true,
    bool applySyncPackFilter = true,
  }) async {
    if (!await Directory(sourceDir).exists()) {
      throw StateError('源目录不存在：$sourceDir');
    }
    return Isolate.run(
      () => _copyContentsSync(
        sourceDir: sourceDir,
        targetDir: targetDir,
        skipDotEntries: skipDotEntries,
        applySyncPackFilter: applySyncPackFilter,
      ),
    );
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
  }) => mirrorContentsExcludingRoot(
    sourceDir: sourceDir,
    targetDir: targetDir,
    skipDotEntries: skipDotEntries,
    applySyncPackFilter: applySyncPackFilter,
    preserveNames: preserveNames,
  );

  /// 与 [mirrorContents] 相同，但额外在根层跳过 [skipRootNames]（不复制也不删除），
  /// 供转换器避开对 `SKILL.md` 先复制再覆写的双写开销。
  Future<SkillFolderCopyResult> mirrorContentsExcludingRoot({
    required String sourceDir,
    required String targetDir,
    bool skipDotEntries = true,
    bool applySyncPackFilter = true,
    Set<String> preserveNames = const {},
    Set<String> skipRootNames = const {},
  }) {
    final preserveList = preserveNames.toList(growable: false);
    final skipRootList = skipRootNames.toList(growable: false);
    return Isolate.run(
      () => _mirrorContentsSync(
        sourceDir: sourceDir,
        targetDir: targetDir,
        skipDotEntries: skipDotEntries,
        applySyncPackFilter: applySyncPackFilter,
        preserveNames: preserveList.toSet(),
        skipRootNames: skipRootList.toSet(),
      ),
    );
  }

  /// 删除目标侧已不在源中的 Skill 包（以及根下其它非点开头多余项）。
  Future<int> removeStaleSkillPackages({
    required String sourceSkillsDir,
    required String targetSkillsDir,
  }) => Isolate.run(
    () => _removeStaleSkillPackagesSync(
      sourceSkillsDir: sourceSkillsDir,
      targetSkillsDir: targetSkillsDir,
    ),
  );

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

SkillFolderCopyResult _copyContentsSync({
  required String sourceDir,
  required String targetDir,
  required bool skipDotEntries,
  required bool applySyncPackFilter,
  Set<String> skipRootNames = const {},
}) {
  final source = Directory(sourceDir);
  if (!source.existsSync()) {
    throw StateError('源目录不存在：$sourceDir');
  }
  final target = Directory(targetDir);
  if (FileSystemEntity.isLinkSync(target.path)) {
    throw FormatException('Linked destination: ${target.path}');
  }
  final targetType = FileSystemEntity.typeSync(target.path, followLinks: false);
  if (targetType == FileSystemEntityType.file) {
    ResilientFileOps.deleteEntityResilientSync(File(target.path));
  }
  target.createSync(recursive: true);

  final rootScope = applySyncPackFilter
      ? const SyncIgnoreScope.empty().enterDirectorySync(source, '')
      : const SyncIgnoreScope.empty();

  return _copyDirSync(
    source: source,
    target: target,
    relPrefix: '',
    skipDotEntries: skipDotEntries,
    applySyncPackFilter: applySyncPackFilter,
    ignoreScope: rootScope,
    rootSourcePath: source.path,
    rootTargetPath: target.path,
    skipRootNames: skipRootNames,
  );
}

SkillFolderCopyResult _mirrorContentsSync({
  required String sourceDir,
  required String targetDir,
  required bool skipDotEntries,
  required bool applySyncPackFilter,
  required Set<String> preserveNames,
  required Set<String> skipRootNames,
}) {
  final source = Directory(sourceDir);
  if (!source.existsSync()) {
    source.createSync(recursive: true);
  }
  if (FileSystemEntity.isLinkSync(targetDir)) {
    throw FormatException('Linked destination: $targetDir');
  }
  final copied = _copyContentsSync(
    sourceDir: source.path,
    targetDir: targetDir,
    skipDotEntries: skipDotEntries,
    applySyncPackFilter: applySyncPackFilter,
    skipRootNames: skipRootNames,
  );
  final rootScope = applySyncPackFilter
      ? const SyncIgnoreScope.empty().enterDirectorySync(source, '')
      : const SyncIgnoreScope.empty();
  final deleted = _deleteExtrasSync(
    sourceDir: source.path,
    targetDir: targetDir,
    relPrefix: '',
    skipDotEntries: skipDotEntries,
    applySyncPackFilter: applySyncPackFilter,
    ignoreScope: rootScope,
    preserveNames: preserveNames,
    skipRootNames: skipRootNames,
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

SkillFolderCopyResult _copyDirSync({
  required Directory source,
  required Directory target,
  required String relPrefix,
  required bool skipDotEntries,
  required bool applySyncPackFilter,
  required SyncIgnoreScope ignoreScope,
  required String rootSourcePath,
  required String rootTargetPath,
  Set<String> skipRootNames = const {},
}) {
  var files = 0;
  var dirs = 0;
  var unchanged = 0;

  for (final entity in source.listSync(followLinks: false)) {
    if (entity is Link) continue;
    final name = p.basename(entity.path);
    if (relPrefix.isEmpty && skipRootNames.contains(name)) continue;
    final relPosix = relPrefix.isEmpty ? name : '$relPrefix/$name';

    if (entity is Directory) {
      if (skipDotEntries && name.startsWith('.')) continue;
      if (applySyncPackFilter) {
        if (SyncPackFilter.shouldSkipSegment(name)) continue;
        if (ignoreScope.matches(relPosix, isDirectory: true)) continue;
      }
      dirs += 1;
      final childTargetPath = p.join(target.path, name);
      final childTargetType = FileSystemEntity.typeSync(
        childTargetPath,
        followLinks: false,
      );
      if (childTargetType == FileSystemEntityType.link) {
        throw FormatException('Linked destination: $childTargetPath');
      }
      if (childTargetType == FileSystemEntityType.file) {
        ResilientFileOps.deleteEntityResilientSync(File(childTargetPath));
      }
      final childTarget = Directory(childTargetPath);
      childTarget.createSync(recursive: true);
      final childScope = applySyncPackFilter
          ? ignoreScope.enterDirectorySync(entity, relPosix)
          : ignoreScope;
      final nested = _copyDirSync(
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
      final destType = FileSystemEntity.typeSync(
        destFile.path,
        followLinks: false,
      );
      if (destType == FileSystemEntityType.link) {
        throw FormatException('Linked destination: ${destFile.path}');
      }
      final wrote = ResilientFileOps.copyFileIfChangedSync(entity, destFile);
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

int _deleteExtrasSync({
  required String sourceDir,
  required String targetDir,
  required String relPrefix,
  required bool skipDotEntries,
  required bool applySyncPackFilter,
  required SyncIgnoreScope ignoreScope,
  Set<String> preserveNames = const {},
  Set<String> skipRootNames = const {},
}) {
  final target = Directory(targetDir);
  if (!target.existsSync()) return 0;

  final sourceNames = <String>{};
  final source = Directory(sourceDir);
  if (source.existsSync()) {
    for (final entity in source.listSync(followLinks: false)) {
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
  for (final entity in target.listSync(followLinks: false)) {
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
    if (relPrefix.isEmpty &&
        (preserveNames.contains(name) || skipRootNames.contains(name))) {
      continue;
    }

    if (!sourceNames.contains(name)) {
      ResilientFileOps.deleteEntityResilientSync(entity);
      deleted += 1;
      continue;
    }

    if (entity is Directory) {
      final childSource = Directory(p.join(sourceDir, name));
      final childScope = applySyncPackFilter
          ? ignoreScope.enterDirectorySync(
              childSource.existsSync() ? childSource : entity,
              relPosix,
            )
          : ignoreScope;
      deleted += _deleteExtrasSync(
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

int _removeStaleSkillPackagesSync({
  required String sourceSkillsDir,
  required String targetSkillsDir,
}) {
  final targetRoot = Directory(targetSkillsDir);
  if (!targetRoot.existsSync()) return 0;

  final keepNames = <String>{};
  final sourceRoot = Directory(sourceSkillsDir);
  if (sourceRoot.existsSync()) {
    for (final entity in sourceRoot.listSync(followLinks: false)) {
      if (entity is! Directory) continue;
      final name = p.basename(entity.path);
      if (name.startsWith('.')) continue;
      if (File(p.join(entity.path, 'SKILL.md')).existsSync()) {
        keepNames.add(name);
      }
    }
  }

  var removed = 0;
  for (final entity in targetRoot.listSync(followLinks: false)) {
    final name = p.basename(entity.path);
    if (name.startsWith('.')) continue;
    if (keepNames.contains(name)) continue;
    ResilientFileOps.deleteEntityResilientSync(entity);
    removed += 1;
  }
  return removed;
}

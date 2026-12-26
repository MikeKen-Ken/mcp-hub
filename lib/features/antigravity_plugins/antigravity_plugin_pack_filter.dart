import 'dart:io';

import 'package:path/path.dart' as p;

import '../../common/resilient_file_ops.dart';
import '../../common/sync_pack_filter.dart';

/// Filters out heavy/machine-local folders (`node_modules`, `.data`, `.git`, etc.)
/// when packaging or copying Antigravity plugins across machines.
abstract final class AntigravityPluginPackFilter {
  static const Set<String> skippedSegments = SyncPackFilter.skippedSegments;

  static const Set<String> skippedBaseNames = SyncPackFilter.skippedBaseNames;

  static bool shouldSkipRelativePath(String relativePosixPath) {
    return SyncPackFilter.shouldSkipRelativePath(relativePosixPath);
  }

  static Future<int> copyFilteredDirectory({
    required String sourceDir,
    required String targetDir,
  }) async {
    final src = Directory(sourceDir);
    if (!await src.exists()) return 0;

    final dst = Directory(targetDir);
    if (await FileSystemEntity.isLink(dst.path)) {
      throw FormatException('Linked destination: ${dst.path}');
    }
    final dstType = await FileSystemEntity.type(dst.path, followLinks: false);
    if (dstType == FileSystemEntityType.file) {
      await ResilientFileOps.deleteEntityResilient(File(dst.path));
    }
    await dst.create(recursive: true);

    final rootScope = await const SyncIgnoreScope.empty().enterDirectory(
      src,
      '',
    );
    return _copyWalk(
      rootTarget: dst.path,
      srcDir: src,
      dstDir: dst,
      relPrefix: '',
      scope: rootScope,
    );
  }

  static Future<int> _copyWalk({
    required String rootTarget,
    required Directory srcDir,
    required Directory dstDir,
    required String relPrefix,
    required SyncIgnoreScope scope,
  }) async {
    var files = 0;
    await for (final entity in srcDir.list(followLinks: false)) {
      if (entity is Link) continue;
      final name = p.basename(entity.path);
      final relPosix = relPrefix.isEmpty ? name : '$relPrefix/$name';

      if (entity is Directory) {
        if (SyncPackFilter.shouldSkipSegment(name)) continue;
        if (scope.matches(relPosix, isDirectory: true)) continue;
        final childDstPath = p.join(dstDir.path, name);
        await ResilientFileOps.assertNoSymlinkBetween(
          rootDir: rootTarget,
          targetPath: childDstPath,
        );
        final childType = await FileSystemEntity.type(
          childDstPath,
          followLinks: false,
        );
        if (childType == FileSystemEntityType.file) {
          await ResilientFileOps.deleteEntityResilient(File(childDstPath));
        }
        final childDst = Directory(childDstPath);
        await childDst.create(recursive: true);
        final childScope = await scope.enterDirectory(entity, relPosix);
        files += await _copyWalk(
          rootTarget: rootTarget,
          srcDir: entity,
          dstDir: childDst,
          relPrefix: relPosix,
          scope: childScope,
        );
      } else if (entity is File) {
        if (!SyncPackFilter.isAllowedDotEntry(name)) {
          if (SyncPackFilter.shouldSkipFileName(name)) continue;
          if (scope.matches(relPosix, isDirectory: false)) continue;
        }
        final destFile = File(p.join(dstDir.path, name));
        await ResilientFileOps.assertNoSymlinkBetween(
          rootDir: rootTarget,
          targetPath: destFile.path,
        );
        await ResilientFileOps.copyFileIfChanged(entity, destFile);
        files += 1;
      }
    }
    return files;
  }
}

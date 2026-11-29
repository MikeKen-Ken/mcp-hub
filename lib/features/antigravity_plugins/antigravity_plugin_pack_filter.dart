import 'dart:io';

import 'package:path/path.dart' as p;

/// Filters out heavy/machine-local folders (`node_modules`, `.data`, `.git`, etc.)
/// when packaging or copying Antigravity plugins across machines.
abstract final class AntigravityPluginPackFilter {
  static const Set<String> skippedSegments = {
    'node_modules',
    '.data',
    '.git',
    '__pycache__',
    '.cache',
    '.venv',
    'venv',
    '.rpt2_cache',
  };

  static const Set<String> skippedBaseNames = {
    '.ds_store',
    'thumbs.db',
  };

  static bool shouldSkipRelativePath(String relativePosixPath) {
    final normalized = relativePosixPath.replaceAll('\\', '/');
    if (normalized.isEmpty) return true;
    final segments = normalized
        .split('/')
        .where((s) => s.isNotEmpty)
        .toList();
    if (segments.isEmpty) return true;

    for (final seg in segments) {
      if (skippedSegments.contains(seg.toLowerCase())) return true;
    }
    final base = segments.last.toLowerCase();
    if (skippedBaseNames.contains(base)) return true;
    if (base.endsWith('.tmp')) return true;
    return false;
  }

  static Future<int> copyFilteredDirectory({
    required String sourceDir,
    required String targetDir,
  }) async {
    final src = Directory(sourceDir);
    if (!await src.exists()) return 0;

    final dst = Directory(targetDir);
    await dst.create(recursive: true);

    var files = 0;
    await for (final entity in src.list(recursive: true, followLinks: false)) {
      if (entity is! File) continue;
      final rel = p.posix.joinAll(
        p.split(p.relative(entity.path, from: src.path)),
      );
      if (shouldSkipRelativePath(rel)) continue;

      final destFile = File(p.joinAll([dst.path, ...rel.split('/')]));
      await destFile.parent.create(recursive: true);
      await entity.copy(destFile.path);
      files += 1;
    }
    return files;
  }
}

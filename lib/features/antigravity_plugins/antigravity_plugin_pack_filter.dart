import '../../common/pruned_dir_walker.dart';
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
  }) => PrunedDirWalker.copyFilteredDirectory(
    sourceDir: sourceDir,
    targetDir: targetDir,
    skipDotEntries: false,
    useSyncPackFilter: true,
    useSyncIgnore: true,
  );
}

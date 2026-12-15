import '../../common/app_locale.dart';
import '../skill_sync/skill_sync_result.dart';

/// One Download / Merge / Upload of Hub configuration (Catalog plus Folder resources).
class HubConfigurationResult {
  const HubConfigurationResult({
    required this.ok,
    required this.message,
    this.partial = false,
    this.catalogOk = false,
    this.pulledFiles = 0,
    this.pushedFiles = 0,
    this.packageCount = 0,
  });

  final bool ok;
  final String message;
  final bool partial;
  final bool catalogOk;
  final int pulledFiles;
  final int pushedFiles;
  final int packageCount;
}

({bool ok, String message}) catalogPackOutcome({
  required bool ok,
  required String successMessage,
  required String? error,
}) {
  if (ok) return (ok: true, message: successMessage);
  return (
    ok: false,
    message: tr(
      'MCP 清单失败：${error ?? tr('未知错误', 'Unknown error')}',
      'Catalog failed: ${error ?? 'Unknown error'}',
    ),
  );
}

HubConfigurationResult combineHubConfigurationPacks({
  required bool catalogOk,
  required String catalogMessage,
  required SkillSyncResult folders,
}) {
  final allOk = catalogOk && folders.ok;
  return HubConfigurationResult(
    ok: allOk,
    catalogOk: catalogOk,
    partial: !allOk && (catalogOk || folders.ok),
    message: '$catalogMessage\n${folders.message}',
    pulledFiles: folders.pulledFiles,
    pushedFiles: folders.pushedFiles,
    packageCount: folders.packageCount,
  );
}

/// Run Catalog and Folder resources concurrently. Continue after errors. No rollback.
Future<HubConfigurationResult> runHubConfigurationPacks({
  required Future<({bool ok, String message})> Function() catalog,
  required Future<SkillSyncResult> Function() folders,
  Future<void> Function()? beforeSync,
}) async {
  if (beforeSync != null) {
    try {
      await beforeSync();
    } catch (_) {}
  }

  Future<({bool ok, String message})> runCatalog() async {
    try {
      return await catalog();
    } catch (error) {
      return (
        ok: false,
        message: tr('MCP 清单失败：$error', 'Catalog failed: $error'),
      );
    }
  }

  Future<SkillSyncResult> runFolders() async {
    try {
      return await folders();
    } catch (error) {
      return SkillSyncResult(
        ok: false,
        message: tr('文件夹资源失败：$error', 'Folder resources failed: $error'),
      );
    }
  }

  final catalogFuture = runCatalog();
  final foldersFuture = runFolders();
  final catalogOutcome = await catalogFuture;
  final folderResult = await foldersFuture;

  return combineHubConfigurationPacks(
    catalogOk: catalogOutcome.ok,
    catalogMessage: catalogOutcome.message,
    folders: folderResult,
  );
}

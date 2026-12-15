import '../../common/app_locale.dart';
import '../../common/package_time.dart';
import '../../webdav/webdav_sync_service.dart';
import '../antigravity_plugins/antigravity_plugins.dart';
import '../skill_sync/skill_sync_service.dart';
import 'hub_configuration_result.dart';

Future<HubConfigurationResult> downloadHubConfigurationPacks({
  required WebDavSyncService webDav,
  required SkillSyncService skillSync,
  AntigravityPluginSyncService? antigravityPlugins,
  Future<void> Function()? beforeSync,
}) {
  return runHubConfigurationPacks(
    beforeSync: beforeSync,
    catalog: () async {
      await webDav.pullNow();
      final skippedHint = webDav.lastOpSkipped
          ? tr('（无变动已跳过）', ' (unchanged, skipped)')
          : '';
      return catalogPackOutcome(
        ok: webDav.status == CatalogSyncStatus.success,
        successMessage: webDav.lastOpSkipped
            ? tr('MCP 清单无变动$skippedHint', 'Catalog unchanged$skippedHint')
            : (webDav.catalogUploadedAt == null
                  ? tr('已下载并替换 MCP 清单', 'Downloaded and replaced the Catalog')
                  : tr(
                      '已下载并替换 MCP 清单（远端版本 ${formatPackageTime(webDav.catalogUploadedAt)}）',
                      'Downloaded and replaced the Catalog (remote version ${formatPackageTime(webDav.catalogUploadedAt)})',
                    )),
        error: webDav.lastError,
      );
    },
    folders: () async {
      if (antigravityPlugins == null) {
        return skillSync.syncAllResourcesFromWebDav();
      }
      final resFuture = skillSync.syncAllResourcesFromWebDav();
      final pluginFuture = antigravityPlugins.pullFromWebDav(
        allowMissingRemote: true,
      );
      final res = await resFuture;
      final pluginRes = await pluginFuture;
      return SkillSyncResult(
        ok: res.ok && pluginRes.ok,
        pulledFiles: res.pulledFiles + pluginRes.pulledFiles,
        packageCount: res.packageCount + pluginRes.packageCount,
        message: '${res.message}；${pluginRes.message}',
      );
    },
  );
}

Future<HubConfigurationResult> mergeHubConfigurationPacks({
  required WebDavSyncService webDav,
  required SkillSyncService skillSync,
  AntigravityPluginSyncService? antigravityPlugins,
  Future<void> Function()? beforeSync,
}) {
  return runHubConfigurationPacks(
    beforeSync: beforeSync,
    catalog: () async {
      await webDav.mergeNow();
      return catalogPackOutcome(
        ok: webDav.status == CatalogSyncStatus.success,
        successMessage: webDav.lastOpSkipped
            ? tr('MCP 清单无变动（无变动已跳过）', 'Catalog unchanged (unchanged, skipped)')
            : tr('已合并 MCP 清单', 'Merged the Catalog'),
        error: webDav.lastError,
      );
    },
    folders: () async {
      if (antigravityPlugins == null) {
        return skillSync.mergeAllResourcesFromWebDav();
      }
      final resFuture = skillSync.mergeAllResourcesFromWebDav();
      final pluginFuture = antigravityPlugins.mergeFromWebDav(
        allowMissingRemote: true,
      );
      final res = await resFuture;
      final pluginRes = await pluginFuture;
      return SkillSyncResult(
        ok: res.ok && pluginRes.ok,
        pulledFiles: res.pulledFiles + pluginRes.pulledFiles,
        packageCount: res.packageCount + pluginRes.packageCount,
        message: '${res.message}；${pluginRes.message}',
      );
    },
  );
}

Future<HubConfigurationResult> uploadHubConfigurationPacks({
  required WebDavSyncService webDav,
  required SkillSyncService skillSync,
  AntigravityPluginSyncService? antigravityPlugins,
  Future<void> Function()? beforeSync,
}) {
  return runHubConfigurationPacks(
    beforeSync: beforeSync,
    catalog: () async {
      await webDav.pushNow(skipEmpty: true);
      return catalogPackOutcome(
        ok: webDav.status == CatalogSyncStatus.success,
        successMessage: webDav.lastOpSkipped
            ? tr('MCP 清单无变动（无变动已跳过）', 'Catalog unchanged (unchanged, skipped)')
            : tr('已上传 MCP 清单', 'Uploaded the Catalog'),
        error: webDav.lastError,
      );
    },
    folders: () async {
      await antigravityPlugins?.refreshLocalPlugins();
      if (antigravityPlugins == null ||
          (antigravityPlugins.selectedDirNames.isEmpty &&
              !antigravityPlugins.hasLocalConfig)) {
        return skillSync.pushAllResourcesToWebDav();
      }
      final resFuture = skillSync.pushAllResourcesToWebDav();
      final pluginFuture = antigravityPlugins.pushToWebDav();
      final res = await resFuture;
      final pluginRes = await pluginFuture;
      return SkillSyncResult(
        ok: res.ok && pluginRes.ok,
        pushedFiles: res.pushedFiles + pluginRes.pushedFiles,
        packageCount: res.packageCount + pluginRes.packageCount,
        message: '${res.message}；${pluginRes.message}',
      );
    },
  );
}

import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import '../features/antigravity_plugins/antigravity_plugins.dart';
import '../features/codex_tweaks/codex_tweaks_sync.dart';
import '../features/config_backup/config_backup.dart';
import '../features/hub_configuration/client_resources.dart';
import '../features/hub_configuration/hub_configuration_result.dart';
import '../features/hub_configuration/portable_settings.dart';
import '../features/hub_configuration/portable_sync.dart';
import '../features/hub_configuration/tray_settings.dart';
import '../models/mcp_server_entry.dart';
import '../services/mcp_paths.dart';
import '../webdav/package_sync_state_store.dart';
import '../webdav/webdav_config.dart';
import '../webdav/webdav_zip_transfer.dart';

/// Coordinates portable multi-device Hub settings, client resources, and Codex
/// Tweaks sync on behalf of `HubController`.
class HubPortableSyncCoordinator {
  const HubPortableSyncCoordinator({
    required this.zipTransfer,
    required this.syncStates,
    required this.autoConfigBackup,
    required this.antigravityPlugins,
    required this.getWebDavConfig,
    required this.getServers,
    required this.setServers,
    required this.saveCatalog,
    required this.repairWorkingDirectories,
    required this.refreshGitManagedFlags,
    required this.refreshClientStatus,
    required this.autoStartEnabledServers,
    required this.consumeDeferredAutoStart,
    required this.isDisposed,
    required this.isShuttingDown,
    required this.notify,
  });

  final WebDavZipTransfer zipTransfer;
  final PackageSyncStateStore syncStates;
  final AutoConfigBackupService autoConfigBackup;
  final AntigravityPluginSyncService antigravityPlugins;
  final WebDavConfig Function() getWebDavConfig;
  final List<McpServerEntry> Function() getServers;
  final void Function(List<McpServerEntry> next) setServers;
  final Future<void> Function(List<McpServerEntry> next) saveCatalog;
  final Future<bool> Function({bool persist}) repairWorkingDirectories;
  final Future<void> Function() refreshGitManagedFlags;
  final Future<void> Function() refreshClientStatus;
  final Future<void> Function() autoStartEnabledServers;
  final bool Function() consumeDeferredAutoStart;
  final bool Function() isDisposed;
  final bool Function() isShuttingDown;
  final void Function() notify;

  Future<HubConfigurationResult> run(
    bool upload,
    HubConfigurationResult base,
  ) async {
    var restoredServers = false;
    var shouldRunAfterDownload = false;
    try {
      final root = CodexTweaksSync.windowsRoot();
      final detected = root != null && await TraySettings.installed();
      final settings = PortableSettings(p.dirname(McpPaths.hubDataRoot!));
      final prefs = await SharedPreferences.getInstance();
      final result = await PortableSync(
        transfer: zipTransfer,
        syncStates: syncStates,
        clients: ClientResources.desktop(skipCodex: false),
        hasCodex: () async => detected,
        tweaks: root == null ? null : CodexTweaksSync(root, transfer: zipTransfer),
        capture: () async => {
          'ui': PortableSettings.exportUi(prefs, autoConfigBackup.settings),
          'servers': settings.exportServers(getServers()),
        },
        restore: (data) async {
          if (isDisposed()) return;
          final rawServers = data['servers'];
          if (rawServers is Map) {
            setServers(settings.restoreServers(getServers(), rawServers));
            await repairWorkingDirectories(persist: false);
            await saveCatalog(getServers());
            restoredServers = true;
            notify();
          }
          final rawUi = data['ui'];
          if (rawUi is Map && !isDisposed()) {
            final updated = await PortableSettings.restoreUi(
              prefs,
              rawUi,
              autoConfigBackup.settings,
            );
            if (!isDisposed()) {
              await autoConfigBackup.updateSettings(updated);
            }
            if (!isDisposed()) {
              await antigravityPlugins.initialize();
            }
          }
        },
      ).run(getWebDavConfig(), upload, base);
      if (!upload) {
        shouldRunAfterDownload = restoredServers || consumeDeferredAutoStart();
      }
      return result;
    } finally {
      if (!upload) {
        consumeDeferredAutoStart();
      }
      if (shouldRunAfterDownload && !isDisposed() && !isShuttingDown()) {
        await refreshGitManagedFlags();
        await refreshClientStatus();
        await autoStartEnabledServers();
      }
    }
  }
}

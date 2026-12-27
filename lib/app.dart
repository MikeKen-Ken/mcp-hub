import 'dart:async';
import 'dart:ui';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import 'app_brand.dart';
import 'common/app_locale.dart';
import 'common/app_theme.dart';
import 'common/app_theme_mode.dart';
import 'controllers/hub_controller.dart';
import 'features/antigravity_plugins/antigravity_plugins.dart';
import 'features/change_diff/change_diff.dart';
import 'features/config_backup/config_backup.dart';
import 'features/hub_configuration/hub_configuration.dart';
import 'features/operation_logs/operation_logs.dart';
import 'features/skill_sync/skill_sync.dart';
import 'features/sync_status/sync_status.dart';
import 'screens/home_screen.dart';
import 'services/hub_mcp_host.dart';
import 'webdav/webdav_sync_service.dart';

class McpHubApp extends StatefulWidget {
  const McpHubApp({super.key});

  @override
  State<McpHubApp> createState() => _McpHubAppState();
}

class _McpHubAppState extends State<McpHubApp> {
  static const MethodChannel _windowThemeChannel = MethodChannel(
    'com.mikeken.mcphub/window_theme',
  );

  AppLifecycleListener? _lifecycleListener;
  bool? _lastSyncedDarkMode;

  @override
  void initState() {
    super.initState();
    _lifecycleListener = AppLifecycleListener(
      onExitRequested: () async {
        if (mounted) {
          await context.read<HubController>().shutdown();
        }
        return AppExitResponse.exit;
      },
    );
  }

  @override
  void dispose() {
    _lifecycleListener?.dispose();
    super.dispose();
  }

  void _scheduleWindowThemeSync(bool isDark) {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.windows) return;
    if (_lastSyncedDarkMode == isDark) return;
    _lastSyncedDarkMode = isDark;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      unawaited(_syncWindowTheme(isDark));
    });
  }

  Future<void> _syncWindowTheme(bool isDark) async {
    try {
      await _windowThemeChannel.invokeMethod<void>('setDarkMode', isDark);
    } on MissingPluginException {
      // Ignored in tests or non-desktop hosts without the Win32 handler.
    } catch (_) {}
  }

  @override
  Widget build(BuildContext context) {
    final hub = context.read<HubController>();
    return MultiProvider(
      providers: [
        ChangeNotifierProvider<OperationLogStore>.value(
          value: hub.operationLogs,
        ),
        ChangeNotifierProvider<HubMcpHost>.value(value: hub.hubMcpHost),
        ChangeNotifierProvider<WebDavSyncService>.value(value: hub.webDavSync),
        ChangeNotifierProvider<SkillSyncService>.value(value: hub.skillSync),
        ChangeNotifierProvider<AntigravityPluginSyncService>.value(
          value: hub.antigravityPlugins,
        ),
        ChangeNotifierProvider<HubConfigurationSession>.value(
          value: hub.hubConfiguration,
        ),
        ChangeNotifierProvider<AutoConfigBackupService>.value(
          value: hub.autoConfigBackup,
        ),
        ChangeNotifierProvider<ChangeDiffService>.value(value: hub.changeDiff),
        ChangeNotifierProvider<LastSyncAttemptStore>.value(
          value: hub.syncAttempts,
        ),
      ],
      child: ListenableBuilder(
        listenable: Listenable.merge([
          AppLocale.notifier,
          AppThemeMode.notifier,
        ]),
        builder: (context, _) => MaterialApp(
          title: AppBrand.displayName,
          debugShowCheckedModeBanner: false,
          theme: AppTheme.light(),
          darkTheme: AppTheme.dark(),
          themeMode: AppThemeMode.current.themeMode,
          builder: (context, child) {
            _scheduleWindowThemeSync(
              Theme.of(context).brightness == Brightness.dark,
            );
            return child ?? const SizedBox.shrink();
          },
          home: const HomeScreen(),
        ),
      ),
    );
  }
}

Future<void> bootstrap() async {
  WidgetsFlutterBinding.ensureInitialized();
  await Future.wait([AppLocale.load(), AppThemeMode.load()]);
  final hub = HubController();
  runApp(ChangeNotifierProvider.value(value: hub, child: const McpHubApp()));
  await hub.load();
}

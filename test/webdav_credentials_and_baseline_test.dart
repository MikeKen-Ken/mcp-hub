import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mcp_hub/common/app_locale.dart';
import 'package:mcp_hub/common/app_theme.dart';
import 'package:mcp_hub/controllers/hub_controller.dart';
import 'package:mcp_hub/features/change_diff/change_diff.dart';
import 'package:mcp_hub/features/config_backup/config_backup.dart';
import 'package:mcp_hub/features/operation_logs/operation_logs.dart';
import 'package:mcp_hub/features/skill_sync/agent_resource_kind.dart';
import 'package:mcp_hub/features/skill_sync/cursor_hooks_bundle.dart';
import 'package:mcp_hub/features/skill_sync/skill_target.dart';
import 'package:mcp_hub/models/mcp_server_entry.dart';
import 'package:mcp_hub/models/mcp_transport.dart';
import 'package:mcp_hub/screens/webdav_settings_screen.dart';
import 'package:mcp_hub/webdav/webdav_config.dart';
import 'package:mcp_hub/webdav/webdav_credential_store.dart';
import 'package:mcp_hub/webdav/webdav_zip_transfer.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  group('WebDavConfigStore & WebDavCredentialStore', () {
    setUp(() {
      SharedPreferences.setMockInitialValues({});
    });

    test('migrates legacy plaintext password from SharedPreferences into credential store', () async {
      final legacyJson = jsonEncode({
        'enabled': true,
        'serverUrl': 'https://dav.example.com/dav/',
        'username': 'alice',
        'password': 'legacy-secret-password',
        'remotePath': '/AgentHub',
        'autoSync': true,
        'autoPull': true,
        'pollIntervalSeconds': 300,
        'pushDebounceSeconds': 15,
      });
      SharedPreferences.setMockInitialValues({
        'mcp_hub_webdav_config': legacyJson,
      });

      final credStore = InMemoryWebDavCredentialStore();
      final store = WebDavConfigStore(credentialStore: credStore);

      final loaded = await store.load();
      expect(loaded.enabled, isTrue);
      expect(loaded.username, 'alice');
      expect(loaded.password, 'legacy-secret-password');
      expect(
        await credStore.readPassword(WebDavConfigStore.defaultAccountKey),
        'legacy-secret-password',
      );

      // SharedPreferences must no longer contain plaintext password.
      final prefs = await SharedPreferences.getInstance();
      final persistedRaw = prefs.getString('mcp_hub_webdav_config');
      expect(persistedRaw, isNotNull);
      final persistedMap = jsonDecode(persistedRaw!) as Map<String, dynamic>;
      expect(persistedMap.containsKey('password'), isFalse);
      expect(persistedRaw, isNot(contains('legacy-secret-password')));

      // Subsequent load still reads password from credential store.
      final reloaded = await store.load();
      expect(reloaded.password, 'legacy-secret-password');
    });

    test('save never persists password to SharedPreferences and empty password deletes credential', () async {
      final credStore = InMemoryWebDavCredentialStore();
      final store = WebDavConfigStore(credentialStore: credStore);

      const config = WebDavConfig(
        enabled: true,
        serverUrl: 'https://dav.example.com/dav/',
        username: 'bob',
        password: 'top-secret-app-password',
        remotePath: '/AgentHub',
        autoSync: true,
        autoPull: false,
        pollIntervalSeconds: 300,
        pushDebounceSeconds: 15,
      );

      await store.save(config);

      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString('mcp_hub_webdav_config');
      expect(raw, isNotNull);
      expect(raw, isNot(contains('top-secret-app-password')));
      expect(
        (jsonDecode(raw!) as Map<String, dynamic>).containsKey('password'),
        isFalse,
      );
      expect(
        await credStore.readPassword(WebDavConfigStore.defaultAccountKey),
        'top-secret-app-password',
      );

      await store.save(config.copyWith(password: ''));
      expect(
        await credStore.readPassword(WebDavConfigStore.defaultAccountKey),
        isNull,
      );
    });

    test('FLUTTER_TEST default WebDavConfigStore instances use isolated per-instance credential stores', () async {
      final storeA = WebDavConfigStore();
      final storeB = WebDavConfigStore();

      await storeA.save(
        const WebDavConfig(
          enabled: true,
          serverUrl: 'https://dav.example.com/dav/',
          username: 'alice',
          password: 'password-only-in-a',
          remotePath: '/AgentHub',
          autoSync: true,
          autoPull: true,
          pollIntervalSeconds: 300,
          pushDebounceSeconds: 15,
        ),
      );

      final fromA = await storeA.load();
      final fromB = await storeB.load();
      expect(fromA.password, 'password-only-in-a');
      expect(fromB.password, isEmpty);
    });
  });

  group('Non-loopback http:// WebDAV guard', () {
    test('isNonLoopbackHttpUrl classifies URLs accurately', () {
      expect(WebDavConfig.isNonLoopbackHttpUrl('http://nas.local/dav'), isTrue);
      expect(
        WebDavConfig.isNonLoopbackHttpUrl('http://192.168.1.50:5005/dav'),
        isTrue,
      );
      expect(
        WebDavConfig.isNonLoopbackHttpUrl('http://example.com/webdav'),
        isTrue,
      );

      expect(
        WebDavConfig.isNonLoopbackHttpUrl('https://dav.jianguoyun.com/dav/'),
        isFalse,
      );
      expect(
        WebDavConfig.isNonLoopbackHttpUrl('http://127.0.0.1:8080/dav'),
        isFalse,
      );
      expect(
        WebDavConfig.isNonLoopbackHttpUrl('http://localhost:8080/dav'),
        isFalse,
      );
      expect(
        WebDavConfig.isNonLoopbackHttpUrl('http://[::1]:8080/dav'),
        isFalse,
      );
      expect(WebDavConfig.isNonLoopbackHttpUrl(''), isFalse);
    });

    test('WebDavZipTransfer.clientFor blocks non-loopback http:// unless allowInsecureHttp is true', () {
      final transfer = WebDavZipTransfer();

      const nonLoopbackBlocked = WebDavConfig(
        enabled: true,
        serverUrl: 'http://192.168.1.20:5005/dav/',
        username: 'user',
        password: 'pw',
        remotePath: '/AgentHub',
        autoSync: true,
        autoPull: true,
        pollIntervalSeconds: 300,
        pushDebounceSeconds: 15,
        allowInsecureHttp: false,
      );
      expect(
        () => transfer.clientFor(nonLoopbackBlocked),
        throwsStateError,
      );

      final nonLoopbackAllowed = nonLoopbackBlocked.copyWith(
        allowInsecureHttp: true,
      );
      expect(transfer.clientFor(nonLoopbackAllowed), isNotNull);

      for (final loopbackUrl in const [
        'http://127.0.0.1:8080/dav/',
        'http://localhost:8080/dav/',
        'http://[::1]:8080/dav/',
      ]) {
        final cfg = nonLoopbackBlocked.copyWith(serverUrl: loopbackUrl);
        expect(transfer.clientFor(cfg), isNotNull);
      }

      final httpsCfg = nonLoopbackBlocked.copyWith(
        serverUrl: 'https://dav.example.com/dav/',
      );
      expect(transfer.clientFor(httpsCfg), isNotNull);
    });

    testWidgets('WebDavSettingsScreen prompts before saving non-loopback http:// URL', (
      tester,
    ) async {
      await tester.binding.setSurfaceSize(const Size(1000, 1600));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      SharedPreferences.setMockInitialValues({});
      await AppLocale.setLanguage(AppLanguage.en);

      final credStore = InMemoryWebDavCredentialStore();
      final configStore = WebDavConfigStore(credentialStore: credStore);
      final hub = HubController(
        initiallyLoading: false,
        webDavConfigStore: configStore,
        operationLogStore: OperationLogStore(persistToFile: false),
      );
      var hubDisposed = false;
      addTearDown(() {
        if (!hubDisposed) {
          hub.dispose();
        }
      });

      await tester.pumpWidget(
        ChangeNotifierProvider.value(
          value: hub,
          child: MaterialApp(
            theme: AppTheme.light(),
            home: const WebDavSettingsScreen(),
          ),
        ),
      );
      await tester.pump();

      await tester.tap(find.byType(SwitchListTile).first);
      await tester.pumpAndSettle();

      final fields = find.byType(TextFormField);
      await tester.enterText(fields.at(0), 'http://nas.local:5005/dav/');
      await tester.pump();
      await tester.enterText(fields.at(1), 'alice');
      await tester.enterText(fields.at(2), 'secret');
      await tester.pump();

      // Disable autoSync / autoPull so saving in test does not start background polling or network calls.
      final switches = find.byType(SwitchListTile);
      await tester.tap(switches.at(1));
      await tester.tap(switches.at(2));
      await tester.pump();

      final saveBtn = find.widgetWithText(FilledButton, 'Save');
      await tester.ensureVisible(saveBtn);
      await tester.pump();
      await tester.tap(saveBtn);
      await tester.pumpAndSettle();

      // Confirmation dialog blocks saving when cancelled.
      expect(find.text('Security Warning: Plaintext HTTP'), findsOneWidget);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(hub.webDavConfig.enabled, isFalse);

      // Re-open and confirm allows saving with allowInsecureHttp = true.
      await tester.tap(saveBtn);
      await tester.pumpAndSettle();
      expect(find.text('Allow Insecure HTTP'), findsOneWidget);
      await tester.tap(find.text('Allow Insecure HTTP'));
      await tester.pumpAndSettle();

      expect(hub.webDavConfig.enabled, isTrue);
      expect(hub.webDavConfig.allowInsecureHttp, isTrue);
      expect(hub.webDavConfig.serverUrl, 'http://nas.local:5005/dav/');

      await tester.pumpWidget(const SizedBox.shrink());
      hubDisposed = true;
      hub.dispose();
    });
  });

  group('SyncBaselineStore env hash masking & symmetric diff', () {
    late Directory tempRoot;
    late Directory liveAgyHomeDir;
    late Directory liveAgyConfigDir;
    late File baselineZip;
    late List<McpServerEntry> servers;

    String liveResourcePath(AgentResourceKind r, SkillTarget t) => switch (r) {
      AgentResourceKind.rule => p.join(liveAgyHomeDir.path, 'GEMINI.md'),
      AgentResourceKind.skill => p.join(liveAgyConfigDir.path, 'skills'),
      AgentResourceKind.hook => p.join(liveAgyConfigDir.path, 'hooks'),
      AgentResourceKind.command => p.join(liveAgyConfigDir.path, 'commands'),
    };

    ConfigBackupService createBackupService() => ConfigBackupService(
      resourceSourcesProvider: () sync* {
        yield ConfigBackupResourceSource(
          sourcePath: liveResourcePath(
            AgentResourceKind.skill,
            SkillTarget.antigravity,
          ),
          zipPath: ConfigBackupPaths.resourceZipDir(
            AgentResourceKind.skill,
            SkillTarget.antigravity,
          ),
        );
      },
      codexAgentsMdPathProvider: () => null,
      antigravityPluginsPathProvider: () => null,
      antigravityConfigLayoutProvider: () => null,
      cursorHooksLayoutProvider: () =>
          CursorHooksLayout(configDirectory: liveAgyConfigDir.path),
    );

    ChangeDiffService createDiffService(ConfigBackupService backupService) =>
        ChangeDiffService(
          loadServers: () async => servers,
          backupService: backupService,
          baselineZipPathProvider: () => baselineZip.path,
          liveResourcePathProvider: liveResourcePath,
          cursorHooksLayoutProvider: () =>
              CursorHooksLayout(configDirectory: liveAgyConfigDir.path),
          codexAgentsMdPathProvider: () => null,
          antigravityPluginsPathProvider: () => null,
          antigravityConfigLayoutProvider: () => null,
        );

    setUp(() async {
      tempRoot = await Directory.systemTemp.createTemp('baseline_env_mask_');
      liveAgyHomeDir = await Directory(
        p.join(tempRoot.path, 'agy_home'),
      ).create(recursive: true);
      liveAgyConfigDir = await Directory(
        p.join(liveAgyHomeDir.path, 'config'),
      ).create(recursive: true);
      baselineZip = File(
        p.join(tempRoot.path, 'snapshots', 'last_sync_baseline.zip'),
      );
      servers = [
        const McpServerEntry(
          id: 'context7',
          name: 'Context7',
          transport: McpTransport.stdio,
          command: 'npx',
          args: ['-y', '@upstash/context7-mcp'],
          env: {
            'API_TOKEN': 'super-secret-token-value',
            'SECONDARY_KEY': 'another-secret-value',
          },
        ),
      ];
    });

    tearDown(() async {
      if (await tempRoot.exists()) {
        await tempRoot.delete(recursive: true);
      }
    });

    test('last_sync_baseline.zip stores zero plaintext env values and computes symmetric diffs', () async {
      final backupService = createBackupService();
      final diffService = createDiffService(backupService);
      addTearDown(diffService.dispose);

      final capture = await diffService.captureSyncBaseline();
      expect(capture.ok, isTrue, reason: capture.message);

      // Inspect last_sync_baseline.zip directly: 0 plaintext env values, keys preserved.
      final archive = ZipDecoder().decodeBytes(await baselineZip.readAsBytes());
      final catalogFile = archive.files.firstWhere(
        (f) => f.name == ConfigBackupPaths.catalogFile,
      );
      final catalogText = utf8.decode(catalogFile.content as List<int>);
      expect(catalogText, isNot(contains('super-secret-token-value')));
      expect(catalogText, isNot(contains('another-secret-value')));

      final catalogMap = jsonDecode(catalogText) as Map<String, dynamic>;
      final savedServers = catalogMap['servers'] as List<dynamic>;
      final savedEnv =
          (savedServers.single as Map<String, dynamic>)['env']
              as Map<String, dynamic>;
      expect(savedEnv.keys, containsAll(['API_TOKEN', 'SECONDARY_KEY']));
      expect(
        savedEnv['API_TOKEN'],
        ConfigBackupService.maskEnvValueDeterministic(
          'API_TOKEN',
          'super-secret-token-value',
        ),
      );
      expect(savedEnv['API_TOKEN'], startsWith('sha256:'));

      // Unchanged env -> 0 false diffs.
      final cleanDiff = await diffService.computeUncommittedDiff();
      expect(cleanDiff.hasBaseline, isTrue);
      expect(cleanDiff.items, isEmpty);
      expect(diffService.uncommittedChangeCount, 0);

      // Changed env value -> detects Modified diff on catalog.json.
      servers = [
        servers.first.copyWith(
          env: {
            'API_TOKEN': 'rotated-secret-token-value',
            'SECONDARY_KEY': 'another-secret-value',
          },
        ),
      ];

      final dirtyDiff = await diffService.computeUncommittedDiff();
      expect(dirtyDiff.hasChanges, isTrue);
      expect(dirtyDiff.items.length, 1);
      expect(dirtyDiff.items.single.key, ConfigBackupPaths.catalogFile);
      expect(dirtyDiff.items.single.status, FileChangeStatus.modified);
      expect(diffService.uncommittedChangeCount, 1);
    });

    test('ConfigBackupService.exportToZip preserves unmasked env for backupHistory mode', () async {
      final backupService = createBackupService();
      final diffService = createDiffService(backupService);
      addTearDown(diffService.dispose);

      final backupZip = p.join(tempRoot.path, 'manual-backup.zip');
      final exported = await backupService.exportToZip(
        zipPath: backupZip,
        servers: servers,
      );
      expect(exported.ok, isTrue, reason: exported.message);

      final archive = ZipDecoder().decodeBytes(
        await File(backupZip).readAsBytes(),
      );
      final catalogFile = archive.files.firstWhere(
        (f) => f.name == ConfigBackupPaths.catalogFile,
      );
      final catalogText = utf8.decode(catalogFile.content as List<int>);
      expect(catalogText, contains('super-secret-token-value'));

      final backupDiff = await diffService.computeBackupDiff(
        beforeZipPath: backupZip,
      );
      expect(backupDiff.hasBaseline, isTrue);
      expect(backupDiff.items, isEmpty);
    });
  });
}

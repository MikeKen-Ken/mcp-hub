import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:mcp_hub/features/antigravity_plugins/antigravity_plugins.dart';
import 'package:mcp_hub/features/sync_status/sync_status.dart';
import 'package:mcp_hub/webdav/webdav_config.dart';
import 'package:mcp_hub/webdav/webdav_zip_paths.dart';
import 'package:mcp_hub/webdav/webdav_zip_transfer.dart';
import 'package:mcp_hub/webdav/zip_directory_codec.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:webdav_client/webdav_client.dart' hide File;

class _InMemoryZipTransfer extends WebDavZipTransfer {
  final Map<String, Uint8List> remoteFiles = {};
  final Map<String, DateTime> remoteModTimes = {};

  @override
  Client? clientFor(WebDavConfig config) =>
      config.isConfigured ? newClient(config.serverUrl) : null;

  @override
  Future<void> uploadFile({
    required Client client,
    required String localPath,
    required String remotePath,
  }) async {
    remoteFiles[remotePath] = await File(localPath).readAsBytes();
    remoteModTimes[remotePath] = DateTime.now().toUtc();
  }

  @override
  Future<Uint8List?> downloadBytes({
    required Client client,
    required String remotePath,
  }) async {
    final data = remoteFiles[remotePath];
    if (data == null) return null;
    return Uint8List.fromList(data);
  }

  @override
  Future<DateTime?> readRemoteModifiedAt({
    required Client client,
    required String remotePath,
  }) async => remoteModTimes[remotePath];
}

void main() {
  const configured = WebDavConfig(
    enabled: true,
    serverUrl: 'https://dav.example.com/',
    username: 'user',
    password: 'secret',
    remotePath: '/AgentHub',
    autoSync: false,
    autoPull: false,
    pollIntervalSeconds: WebDavConfig.defaultPollIntervalSeconds,
    pushDebounceSeconds: WebDavConfig.defaultPushDebounceSeconds,
  );

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  test('区分自研插件与市场/外部插件，默认仅勾选自研插件', () async {
    final temp = await Directory.systemTemp.createTemp('ag_plugin_detect_');
    addTearDown(() async => temp.delete(recursive: true));

    // 1) Custom plugin
    final customDir = Directory(p.join(temp.path, 'bat-runner'))..createSync();
    File(p.join(customDir.path, 'plugin.json')).writeAsStringSync(
      jsonEncode({'name': 'bat-runner', 'displayName': 'BAT 启动器'}),
    );
    File(p.join(customDir.path, 'package.json')).writeAsStringSync('{}');

    // 2) Marketplace plugin with .agy-install.json
    final extDir = Directory(p.join(temp.path, 'agy-powertools'))..createSync();
    File(p.join(extDir.path, 'plugin.json')).writeAsStringSync(
      jsonEncode({'name': 'agy-powertools'}),
    );
    File(p.join(extDir.path, '.agy-install.json')).writeAsStringSync('{}');

    // 3) Official Google marketplace plugin by known name
    final gdocsDir = Directory(p.join(temp.path, 'gdocs'))..createSync();
    File(p.join(gdocsDir.path, 'plugin.json')).writeAsStringSync(
      jsonEncode({'name': 'gdocs'}),
    );

    // 4) Legacy numeric catalog id plugin
    final numDir = Directory(p.join(temp.path, '-18707324'))..createSync();
    File(p.join(numDir.path, 'plugin.json')).writeAsStringSync(
      jsonEncode({'name': 'legacy-market'}),
    );

    final scanned = await AntigravityPluginInfo.scanDirectory(temp.path);
    expect(scanned.length, 4);

    final store = AntigravityPluginSelectionStore();
    await store.load();
    final byDir = {for (final item in scanned) item.dirName: item};
    expect(byDir['bat-runner']!.isExternalOrMarketplace, isFalse);
    expect(store.isSelected(byDir['bat-runner']!), isTrue);

    expect(byDir['agy-powertools']!.isExternalOrMarketplace, isTrue);
    expect(store.isSelected(byDir['agy-powertools']!), isFalse);

    expect(byDir['gdocs']!.isExternalOrMarketplace, isTrue);
    expect(store.isSelected(byDir['gdocs']!), isFalse);

    expect(byDir['-18707324']!.isExternalOrMarketplace, isTrue);
    expect(store.isSelected(byDir['-18707324']!), isFalse);
  });

  test('打包过滤 node_modules/.data/.git，应用不破坏市场插件与 .data 且自动装依赖', () async {
    final temp = await Directory.systemTemp.createTemp('ag_plugin_sync_');
    addTearDown(() async => temp.delete(recursive: true));

    final machineAPlugins = Directory(p.join(temp.path, 'a_plugins'))..createSync();
    final machineACache = Directory(p.join(temp.path, 'a_cache'))..createSync();

    // Machine A: custom plugin bat-runner with node_modules & .data + marketplace gdocs
    final aBat = Directory(p.join(machineAPlugins.path, 'bat-runner'))..createSync();
    File(p.join(aBat.path, 'plugin.json')).writeAsStringSync(
      jsonEncode({'name': 'bat-runner', 'version': '1.0.0'}),
    );
    File(p.join(aBat.path, 'package.json')).writeAsStringSync(
      jsonEncode({'name': 'bat-runner'}),
    );
    Directory(p.join(aBat.path, 'dist')).createSync();
    File(p.join(aBat.path, 'dist', 'app.html')).writeAsStringSync('<html>ok</html>');
    Directory(p.join(aBat.path, 'node_modules', 'zod')).createSync(recursive: true);
    File(p.join(aBat.path, 'node_modules', 'zod', 'index.js')).writeAsStringSync('// heavy');
    Directory(p.join(aBat.path, '.data')).createSync();
    File(p.join(aBat.path, '.data', 'state.json')).writeAsStringSync('{"a":1}');

    final aGdocs = Directory(p.join(machineAPlugins.path, 'gdocs'))..createSync();
    File(p.join(aGdocs.path, 'plugin.json')).writeAsStringSync('{"name":"gdocs"}');

    final transfer = _InMemoryZipTransfer();
    final serviceA = AntigravityPluginSyncService(
      loadConfig: () async => configured,
      pluginsDirProvider: () => machineAPlugins.path,
      cacheDirProvider: () => machineACache.path,
      zipTransfer: transfer,
      zipCodec: const ZipDirectoryCodec(),
    );
    await serviceA.initialize();

    final pushRes = await serviceA.pushToWebDav();
    expect(pushRes.ok, isTrue, reason: pushRes.message);
    final remoteZip = WebDavZipPaths.antigravityPluginsZip(configured);
    expect(transfer.remoteFiles.containsKey(remoteZip), isTrue);

    // Machine B: already has gdocs + existing bat-runner/.data/state.json
    final machineBPlugins = Directory(p.join(temp.path, 'b_plugins'))..createSync();
    final machineBCache = Directory(p.join(temp.path, 'b_cache'))..createSync();
    final bGdocs = Directory(p.join(machineBPlugins.path, 'gdocs'))..createSync();
    File(p.join(bGdocs.path, 'plugin.json')).writeAsStringSync('{"name":"gdocs","keep":true}');
    final bBatData = Directory(p.join(machineBPlugins.path, 'bat-runner', '.data'))
      ..createSync(recursive: true);
    File(p.join(bBatData.path, 'state.json')).writeAsStringSync('{"machine":"B"}');

    final npmCalls = <(String exe, List<String> args, String cwd)>[];
    final serviceB = AntigravityPluginSyncService(
      loadConfig: () async => configured,
      pluginsDirProvider: () => machineBPlugins.path,
      cacheDirProvider: () => machineBCache.path,
      zipTransfer: transfer,
      zipCodec: const ZipDirectoryCodec(),
      depsInstaller: AntigravityPluginDeps(
        runner: (exe, args, cwd) async {
          npmCalls.add((exe, args, cwd));
          return (exitCode: 0, stderr: '');
        },
      ),
    );
    await serviceB.initialize();

    final pullRes = await serviceB.pullFromWebDav();
    expect(pullRes.ok, isTrue, reason: pullRes.message);
    // Excluded heavy/local dirs in cache
    expect(
      Directory(p.join(machineBCache.path, 'bat-runner', 'node_modules')).existsSync(),
      isFalse,
    );
    expect(
      Directory(p.join(machineBCache.path, 'bat-runner', '.data')).existsSync(),
      isFalse,
    );
    expect(
      Directory(p.join(machineBCache.path, 'gdocs')).existsSync(),
      isFalse,
    );

    final applyRes = await serviceB.applyFromCache();
    expect(applyRes.ok, isTrue, reason: applyRes.message);

    // Deployed bat-runner files, preserved gdocs & machine B's .data, triggered npm install
    expect(
      File(p.join(machineBPlugins.path, 'bat-runner', 'dist', 'app.html')).readAsStringSync(),
      '<html>ok</html>',
    );
    expect(
      File(p.join(machineBPlugins.path, 'bat-runner', '.data', 'state.json')).readAsStringSync(),
      '{"machine":"B"}',
    );
    expect(
      File(p.join(machineBPlugins.path, 'gdocs', 'plugin.json')).readAsStringSync(),
      '{"name":"gdocs","keep":true}',
    );
    expect(npmCalls.length, 1);
    expect(npmCalls.first.$2, containsAll(['install', '--omit=dev']));
  });

  test('合并模式保留本机独有的未上传插件', () async {
    final temp = await Directory.systemTemp.createTemp('ag_plugin_merge_');
    addTearDown(() async => temp.delete(recursive: true));

    final pluginsDir = Directory(p.join(temp.path, 'plugins'))..createSync();
    final cacheDir = Directory(p.join(temp.path, 'cache'))..createSync();
    final remoteSrc = Directory(p.join(temp.path, 'remote_src'))..createSync();
    final remoteZipFile = File(p.join(temp.path, 'remote.zip'));

    // Remote has plugin-remote
    final rPlugin = Directory(p.join(remoteSrc.path, 'plugin-remote'))..createSync();
    File(p.join(rPlugin.path, 'plugin.json')).writeAsStringSync('{"name":"plugin-remote"}');
    await const ZipDirectoryCodec().packDirectory(
      sourceDir: remoteSrc.path,
      zipPath: remoteZipFile.path,
      skipDotEntries: false,
    );

    // Local has plugin-local
    final lPlugin = Directory(p.join(pluginsDir.path, 'plugin-local'))..createSync();
    File(p.join(lPlugin.path, 'plugin.json')).writeAsStringSync('{"name":"plugin-local"}');

    final transfer = _InMemoryZipTransfer();
    transfer.remoteFiles[WebDavZipPaths.antigravityPluginsZip(configured)] =
        await remoteZipFile.readAsBytes();

    final service = AntigravityPluginSyncService(
      loadConfig: () async => configured,
      pluginsDirProvider: () => pluginsDir.path,
      cacheDirProvider: () => cacheDir.path,
      zipTransfer: transfer,
    );
    await service.initialize();

    final mergeRes = await service.mergeFromWebDav();
    expect(mergeRes.ok, isTrue, reason: mergeRes.message);
    expect(service.cachedPluginNames, containsAll(['plugin-local', 'plugin-remote']));
  });

  test('同步并合并 Antigravity 配置与 plugin_data，保护本机主机名、二进制与账号凭据', () async {
    final temp = await Directory.systemTemp.createTemp('ag_config_sync_');
    addTearDown(() async => temp.delete(recursive: true));

    AntigravityConfigLayout makeLayout(String rootName) {
      final root = p.join(temp.path, rootName);
      return AntigravityConfigLayout(
        homeDir: root,
        configJsonPath: p.join(root, 'config', 'config.json'),
        sidecarsDir: p.join(root, 'config', 'sidecars'),
        pluginDataDir: p.join(root, 'antigravity', 'plugin_data'),
      );
    }

    final aPlugins = Directory(p.join(temp.path, 'a_plugins'))..createSync();
    final aCache = Directory(p.join(temp.path, 'a_cache'))..createSync();
    final aLayout = makeLayout('a_home');
    File(aLayout.configJsonPath)
      ..parent.createSync(recursive: true)
      ..writeAsStringSync(
        jsonEncode({
          'plugins': {'agy-powertools': {'enabled': true}},
          'userSettings': {
            'themeMode': 'THEME_MODE_DARK',
            'remoteControlHostname': 'host-a',
          },
        }),
      );
    Directory(aLayout.sidecarsDir).createSync(recursive: true);
    File(p.join(aLayout.sidecarsDir, 'custom.json')).writeAsStringSync('{"s":1}');
    Directory(p.join(aLayout.pluginDataDir, 'agy-powertools'))
        .createSync(recursive: true);
    File(p.join(aLayout.pluginDataDir, 'agy-powertools', 'settings.json'))
        .writeAsStringSync('{"refresh":30}');
    File(p.join(aLayout.pluginDataDir, 'agy-powertools', 'accounts.json'))
        .writeAsStringSync('{"secret":"a"}');
    File(p.join(aLayout.pluginDataDir, 'agy-powertools', 'db-events-cache.json'))
        .writeAsStringSync('{}');
    Directory(p.join(aLayout.pluginDataDir, 'gdocs', 'bin'))
        .createSync(recursive: true);
    File(p.join(aLayout.pluginDataDir, 'gdocs', 'bin', 'gdocs.exe'))
        .writeAsStringSync('exe-a');

    final transfer = _InMemoryZipTransfer();
    final serviceA = AntigravityPluginSyncService(
      loadConfig: () async => configured,
      pluginsDirProvider: () => aPlugins.path,
      cacheDirProvider: () => aCache.path,
      configLayoutProvider: () => aLayout,
      zipTransfer: transfer,
    );
    await serviceA.initialize();
    expect(serviceA.hasLocalConfig, isTrue);

    final pushRes = await serviceA.pushToWebDav();
    expect(pushRes.ok, isTrue, reason: pushRes.message);

    final bPlugins = Directory(p.join(temp.path, 'b_plugins'))..createSync();
    final bCache = Directory(p.join(temp.path, 'b_cache'))..createSync();
    final bLayout = makeLayout('b_home');
    File(bLayout.configJsonPath)
      ..parent.createSync(recursive: true)
      ..writeAsStringSync(
        jsonEncode({
          'plugins': {'local-only': {'enabled': true}},
          'userSettings': {'remoteControlHostname': 'host-b'},
        }),
      );
    Directory(p.join(bLayout.pluginDataDir, 'agy-powertools'))
        .createSync(recursive: true);
    File(p.join(bLayout.pluginDataDir, 'agy-powertools', 'accounts.json'))
        .writeAsStringSync('{"secret":"b"}');
    File(p.join(bLayout.pluginDataDir, 'agy-powertools', 'stale.json'))
        .writeAsStringSync('remove');
    Directory(p.join(bLayout.pluginDataDir, 'gdocs', 'bin'))
        .createSync(recursive: true);
    File(p.join(bLayout.pluginDataDir, 'gdocs', 'bin', 'gdocs.exe'))
        .writeAsStringSync('exe-b');

    final serviceB = AntigravityPluginSyncService(
      loadConfig: () async => configured,
      pluginsDirProvider: () => bPlugins.path,
      cacheDirProvider: () => bCache.path,
      configLayoutProvider: () => bLayout,
      zipTransfer: transfer,
    );
    await serviceB.initialize();

    final mergeRes = await serviceB.mergeFromWebDav();
    expect(mergeRes.ok, isTrue, reason: mergeRes.message);
    expect(serviceB.hasCachedConfig, isTrue);

    // Ensure excluded files were not pulled into cache
    expect(
      File(
        p.join(
          bCache.path,
          AntigravityConfigSync.bundleDirName,
          'plugin_data',
          'agy-powertools',
          'accounts.json',
        ),
      ).existsSync(),
      isFalse,
    );
    expect(
      File(
        p.join(
          bCache.path,
          AntigravityConfigSync.bundleDirName,
          'plugin_data',
          'gdocs',
          'bin',
          'gdocs.exe',
        ),
      ).existsSync(),
      isFalse,
    );

    final applyRes = await serviceB.applyFromCache();
    expect(applyRes.ok, isTrue, reason: applyRes.message);

    final appliedConfig =
        jsonDecode(File(bLayout.configJsonPath).readAsStringSync())
            as Map<String, dynamic>;
    expect(
      (appliedConfig['userSettings'] as Map)['remoteControlHostname'],
      'host-b',
    );
    expect((appliedConfig['userSettings'] as Map)['themeMode'], 'THEME_MODE_DARK');
    expect((appliedConfig['plugins'] as Map).containsKey('agy-powertools'), isTrue);
    expect((appliedConfig['plugins'] as Map).containsKey('local-only'), isTrue);
    expect(
      File(p.join(bLayout.sidecarsDir, 'custom.json')).readAsStringSync(),
      '{"s":1}',
    );
    expect(
      File(p.join(bLayout.pluginDataDir, 'agy-powertools', 'settings.json'))
          .readAsStringSync(),
      '{"refresh":30}',
    );
    // Merge preserves local non-excluded items
    expect(
      File(p.join(bLayout.pluginDataDir, 'agy-powertools', 'stale.json'))
          .existsSync(),
      isTrue,
    );
    expect(
      File(p.join(bLayout.pluginDataDir, 'agy-powertools', 'accounts.json'))
          .readAsStringSync(),
      '{"secret":"b"}',
    );
    expect(
      File(p.join(bLayout.pluginDataDir, 'gdocs', 'bin', 'gdocs.exe'))
          .readAsStringSync(),
      'exe-b',
    );

    // Pull (replace cache) + apply removes stale non-excluded items while preserving binaries & credentials
    final pullRes = await serviceB.pullFromWebDav();
    expect(pullRes.ok, isTrue, reason: pullRes.message);
    final applyAfterPull = await serviceB.applyFromCache();
    expect(applyAfterPull.ok, isTrue, reason: applyAfterPull.message);
    expect(
      File(p.join(bLayout.pluginDataDir, 'agy-powertools', 'stale.json'))
          .existsSync(),
      isFalse,
    );
    expect(
      File(p.join(bLayout.pluginDataDir, 'agy-powertools', 'accounts.json'))
          .readAsStringSync(),
      '{"secret":"b"}',
    );
    expect(
      File(p.join(bLayout.pluginDataDir, 'gdocs', 'bin', 'gdocs.exe'))
          .readAsStringSync(),
      'exe-b',
    );
  });

  test('手动下载/合并远端缺失插件包时记录失败 attempt，批量允许缺失时不记录', () async {
    final temp = await Directory.systemTemp.createTemp('ag_plugin_attempt_');
    addTearDown(() async => temp.delete(recursive: true));

    final pluginsDir = Directory(p.join(temp.path, 'plugins'))..createSync();
    final cacheDir = Directory(p.join(temp.path, 'cache'))..createSync();
    final attempts = LastSyncAttemptStore();
    final service = AntigravityPluginSyncService(
      loadConfig: () async => configured,
      pluginsDirProvider: () => pluginsDir.path,
      cacheDirProvider: () => cacheDir.path,
      zipTransfer: _InMemoryZipTransfer(),
      attemptStore: attempts,
    );
    await service.initialize();

    final allowMissing = await service.pullFromWebDav(allowMissingRemote: true);
    expect(allowMissing.ok, isTrue);
    expect(attempts.get(LastSyncAttemptKeys.antigravityPlugins), isNull);

    final manualMissing = await service.pullFromWebDav();
    expect(manualMissing.ok, isFalse);
    expect(attempts.get(LastSyncAttemptKeys.antigravityPlugins)?.ok, isFalse);
    expect(
      attempts.toStatusJson().containsKey(LastSyncAttemptKeys.antigravityPlugins),
      isTrue,
    );
  });
}

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart' show ZipDecoder;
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
  Future<void> uploadBytes({
    required Client client,
    required Uint8List bytes,
    required String remotePath,
  }) async {
    remoteFiles[remotePath] = Uint8List.fromList(bytes);
    remoteModTimes[remotePath] = DateTime.now().toUtc();
  }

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
  Future<RemoteFileStat?> readRemoteStat({
    required Client client,
    required String remotePath,
    bool forceRefresh = false,
  }) async {
    final data = remoteFiles[remotePath];
    if (data == null) return null;
    return RemoteFileStat(
      modifiedAt: remoteModTimes[remotePath],
      size: data.length,
    );
  }

  @override
  Future<DateTime?> readRemoteModifiedAt({
    required Client client,
    required String remotePath,
  }) async => remoteModTimes[remotePath];
}

void main() {
  test('exclude migrated caches and SQLite sidecars, keep user backups', () {
    bool excluded(String name) => AntigravityConfigSync.isPluginDataExcluded(
      ['plugin', 'data', name], isDirectory: false,
    );
    for (final suffix in ['json.migrated.bak', 'sqlite-wal', 'sqlite-shm', 'sqlite-journal']) {
      expect(excluded('events-CACHE.$suffix'), isTrue);
    }
    expect(excluded('settings.json.migrated.bak'), isFalse);
  });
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

  test('区分自研插件与市场/外部插件，默认全选所有本地插件并支持手动取消勾选', () async {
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
    expect(store.isSelected(byDir['agy-powertools']!), isTrue);

    expect(byDir['gdocs']!.isExternalOrMarketplace, isTrue);
    expect(store.isSelected(byDir['gdocs']!), isTrue);

    expect(byDir['-18707324']!.isExternalOrMarketplace, isTrue);
    expect(store.isSelected(byDir['-18707324']!), isTrue);

    await store.setSelected('gdocs', false);
    expect(store.isSelected(byDir['gdocs']!), isFalse);
  });

  test('打包过滤 node_modules/.data/.git，应用全量镜像删除多余插件并保留已保留插件 .data', () async {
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
    await serviceA.setPluginSelected('gdocs', false);

    final pushRes = await serviceA.pushToWebDav();
    expect(pushRes.ok, isTrue, reason: pushRes.message);
    final remoteZip = WebDavZipPaths.antigravityPluginsZip(configured);
    expect(transfer.remoteFiles.containsKey(remoteZip), isTrue);

    // Machine B: already has gdocs + obsolete-local + existing bat-runner/.data/state.json
    final machineBPlugins = Directory(p.join(temp.path, 'b_plugins'))..createSync();
    final machineBCache = Directory(p.join(temp.path, 'b_cache'))..createSync();
    final bGdocs = Directory(p.join(machineBPlugins.path, 'gdocs'))..createSync();
    File(p.join(bGdocs.path, 'plugin.json')).writeAsStringSync('{"name":"gdocs","keep":true}');
    final bObsolete = Directory(p.join(machineBPlugins.path, 'obsolete-local'))..createSync();
    File(p.join(bObsolete.path, 'plugin.json')).writeAsStringSync('{"name":"obsolete-local"}');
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

    // Deployed bat-runner files, preserved machine B's .data, removed extra plugins missing from cache, triggered npm install
    expect(
      File(p.join(machineBPlugins.path, 'bat-runner', 'dist', 'app.html')).readAsStringSync(),
      '<html>ok</html>',
    );
    expect(
      File(p.join(machineBPlugins.path, 'bat-runner', '.data', 'state.json')).readAsStringSync(),
      '{"machine":"B"}',
    );
    expect(Directory(p.join(machineBPlugins.path, 'gdocs')).existsSync(), isFalse);
    expect(Directory(p.join(machineBPlugins.path, 'obsolete-local')).existsSync(), isFalse);
    expect(applyRes.message, contains('清理多余插件 2 个'));
    expect(npmCalls.length, 1);
    expect(
      npmCalls.first.$2,
      containsAll(['install', '--omit=dev', '--ignore-scripts']),
    );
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
    File(p.join(aLayout.pluginDataDir, 'agy-powertools', 'quota-snapshots.json'))
        .writeAsStringSync('{"q":1}');
    File(p.join(aLayout.pluginDataDir, 'agy-client-tweaks', 'inspector-snapshots.json'))
      ..parent.createSync(recursive: true)
      ..writeAsStringSync('{"s":1}');
    File(p.join(aLayout.pluginDataDir, 'bat-runner', 'debug-calls.jsonl'))
      ..parent.createSync(recursive: true)
      ..writeAsStringSync('{"call":1}\n');
    File(p.join(aLayout.pluginDataDir, 'bat-runner', 'state.json'))
        .writeAsStringSync('{"favorites":{"demo":true}}');
    Directory(p.join(aLayout.pluginDataDir, 'agy-powertools', 'staging'))
        .createSync(recursive: true);
    File(p.join(aLayout.pluginDataDir, 'agy-powertools', 'staging', 'worker.mjs'))
        .writeAsStringSync('console.log(1);');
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

    final pluginData = p.join(aLayout.pluginDataDir, 'agy-powertools');
    final transient = [
      'db-events-cache.json.migrated.bak',
      'events-cache.json.bak',
      'events-cache.json.bak.1',
      'data.sqlite-wal',
      'other.db-shm',
      'quota-snapshots.json.migrated.bak',
    ];
    for (final name in transient) {
      File(p.join(pluginData, name)).writeAsStringSync('v1');
    }
    final userBackup = File(p.join(pluginData, 'settings.json.bak'))
      ..writeAsStringSync('v1');
    final pushRes = await serviceA.pushToWebDav();
    expect(pushRes.ok, isTrue, reason: pushRes.message);
    final zip = transfer.remoteFiles.values.single;
    final names = ZipDecoder().decodeBytes(zip).files
        .map((file) => p.posix.basename(file.name)).toSet();
    expect(names, contains('settings.json.bak'));
    for (final name in transient) {
      expect(names, isNot(contains(name)));
      File(p.join(pluginData, name)).writeAsStringSync('v2');
    }
    final repeat = await serviceA.pushToWebDav();
    expect(repeat.ok, isTrue, reason: repeat.message);
    expect(transfer.remoteFiles.values.single, same(zip));
    userBackup.writeAsStringSync('v2');
    final changed = await serviceA.pushToWebDav();
    expect(changed.ok, isTrue, reason: changed.message);
    expect(transfer.remoteFiles.values.single, isNot(same(zip)));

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
    expect(
      File(
        p.join(
          bCache.path,
          AntigravityConfigSync.bundleDirName,
          'plugin_data',
          'agy-powertools',
          'quota-snapshots.json',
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
          'agy-client-tweaks',
          'inspector-snapshots.json',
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
          'bat-runner',
          'debug-calls.jsonl',
        ),
      ).existsSync(),
      isFalse,
    );
    expect(
      Directory(
        p.join(
          bCache.path,
          AntigravityConfigSync.bundleDirName,
          'plugin_data',
          'agy-powertools',
          'staging',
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
    expect(
      File(p.join(bLayout.pluginDataDir, 'bat-runner', 'state.json'))
          .readAsStringSync(),
      '{"favorites":{"demo":true}}',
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

  test('零变动快速路径：Antigravity 运行中且内容一致时直接跳过且不暂缓', () async {
    final temp = await Directory.systemTemp.createTemp('ag_plugin_nochange_');
    addTearDown(() async => temp.delete(recursive: true));

    final pluginsDir = Directory(p.join(temp.path, 'plugins'))..createSync();
    final cacheDir = Directory(p.join(temp.path, 'cache'))..createSync();
    final layout = AntigravityConfigLayout(
      homeDir: p.join(temp.path, 'home'),
      configJsonPath: p.join(temp.path, 'home', 'config', 'config.json'),
      sidecarsDir: p.join(temp.path, 'home', 'config', 'sidecars'),
      pluginDataDir: p.join(temp.path, 'home', 'antigravity', 'plugin_data'),
    );

    // Identical cold plugin in cache and local
    for (final root in [pluginsDir.path, cacheDir.path]) {
      final dir = Directory(p.join(root, 'bat-runner'))..createSync(recursive: true);
      File(p.join(dir.path, 'plugin.json')).writeAsStringSync('{"name":"bat-runner"}');
      File(p.join(dir.path, 'mcp_config.json')).writeAsStringSync('{"mcpServers":{}}');
    }
    // Identical config.json in cache and local
    final cachedCfgDir = Directory(p.join(cacheDir.path, AntigravityConfigSync.bundleDirName))
      ..createSync(recursive: true);
    const cfgRaw = '{"userSettings":{"themeMode":"THEME_MODE_DARK"}}';
    File(p.join(cachedCfgDir.path, 'config.json')).writeAsStringSync(cfgRaw);
    File(layout.configJsonPath)
      ..parent.createSync(recursive: true)
      ..writeAsStringSync(cfgRaw);

    final service = AntigravityPluginSyncService(
      loadConfig: () async => configured,
      pluginsDirProvider: () => pluginsDir.path,
      cacheDirProvider: () => cacheDir.path,
      configLayoutProvider: () => layout,
      processDetector: AntigravityProcessDetector(
        detectFn: () async => const AntigravityRuntimeStatus(
          isRunning: true,
          pids: [1234],
        ),
      ),
      enableAutoApplyOnExit: false,
    );
    await service.initialize();

    final res = await service.applyFromCache();
    expect(res.ok, isTrue, reason: res.message);
    expect(service.hasPendingColdApply, isFalse);
    expect(service.lastFailureReasons, isEmpty);
    expect(res.message, contains('无需重启'));
  });

  test('默认直接增量热写：Antigravity 运行中时一次直接写入并附带非阻塞重启提示', () async {
    final temp = await Directory.systemTemp.createTemp('ag_plugin_direct_');
    addTearDown(() async => temp.delete(recursive: true));

    final pluginsDir = Directory(p.join(temp.path, 'plugins'))..createSync();
    final cacheDir = Directory(p.join(temp.path, 'cache'))..createSync();
    final layout = AntigravityConfigLayout(
      homeDir: p.join(temp.path, 'home'),
      configJsonPath: p.join(temp.path, 'home', 'config', 'config.json'),
      sidecarsDir: p.join(temp.path, 'home', 'config', 'sidecars'),
      pluginDataDir: p.join(temp.path, 'home', 'antigravity', 'plugin_data'),
    );

    final hotCache = Directory(p.join(cacheDir.path, 'hot-skills'))..createSync();
    File(p.join(hotCache.path, 'plugin.json')).writeAsStringSync('{"name":"hot-skills"}');

    final coldCache = Directory(p.join(cacheDir.path, 'cold-mcp'))..createSync();
    File(p.join(coldCache.path, 'plugin.json')).writeAsStringSync('{"name":"cold-mcp"}');
    File(p.join(coldCache.path, 'mcp_config.json')).writeAsStringSync('{"mcpServers":{}}');

    final cfgCache = Directory(p.join(cacheDir.path, AntigravityConfigSync.bundleDirName))
      ..createSync(recursive: true);
    File(p.join(cfgCache.path, 'config.json')).writeAsStringSync('{"plugins":{"cold-mcp":{"enabled":true}}}');
    File(layout.configJsonPath)
      ..parent.createSync(recursive: true)
      ..writeAsStringSync('{"plugins":{}}');

    final service = AntigravityPluginSyncService(
      loadConfig: () async => configured,
      pluginsDirProvider: () => pluginsDir.path,
      cacheDirProvider: () => cacheDir.path,
      configLayoutProvider: () => layout,
      processDetector: AntigravityProcessDetector(
        detectFn: () async => const AntigravityRuntimeStatus(isRunning: true),
      ),
      enableAutoApplyOnExit: false,
    );
    await service.initialize();

    final res = await service.applyFromCache();
    expect(res.ok, isTrue, reason: res.message);
    expect(File(p.join(pluginsDir.path, 'hot-skills', 'plugin.json')).existsSync(), isTrue);
    expect(File(p.join(pluginsDir.path, 'cold-mcp', 'plugin.json')).existsSync(), isTrue);
    expect(File(layout.configJsonPath).readAsStringSync(), contains('cold-mcp'));
    expect(service.hasPendingColdApply, isFalse);
    expect(res.message, contains('已直接写入'));
  });

  test('热/冷分层（保守模式）：运行中热插件即时写入，冷插件与 config.json 暂缓至退出后生效', () async {
    final temp = await Directory.systemTemp.createTemp('ag_plugin_layered_');
    addTearDown(() async => temp.delete(recursive: true));

    final pluginsDir = Directory(p.join(temp.path, 'plugins'))..createSync();
    final cacheDir = Directory(p.join(temp.path, 'cache'))..createSync();
    final layout = AntigravityConfigLayout(
      homeDir: p.join(temp.path, 'home'),
      configJsonPath: p.join(temp.path, 'home', 'config', 'config.json'),
      sidecarsDir: p.join(temp.path, 'home', 'config', 'sidecars'),
      pluginDataDir: p.join(temp.path, 'home', 'antigravity', 'plugin_data'),
    );

    // Hot plugin (no sidecars, no mcp_config.json)
    final hotCache = Directory(p.join(cacheDir.path, 'hot-skills'))..createSync();
    File(p.join(hotCache.path, 'plugin.json')).writeAsStringSync('{"name":"hot-skills"}');

    // Cold plugin (has mcp_config.json)
    final coldCache = Directory(p.join(cacheDir.path, 'cold-mcp'))..createSync();
    File(p.join(coldCache.path, 'plugin.json')).writeAsStringSync('{"name":"cold-mcp"}');
    File(p.join(coldCache.path, 'mcp_config.json')).writeAsStringSync('{"mcpServers":{}}');

    // Changed config.json
    final cfgCache = Directory(p.join(cacheDir.path, AntigravityConfigSync.bundleDirName))
      ..createSync(recursive: true);
    File(p.join(cfgCache.path, 'config.json')).writeAsStringSync('{"plugins":{"cold-mcp":{"enabled":true}}}');
    File(layout.configJsonPath)
      ..parent.createSync(recursive: true)
      ..writeAsStringSync('{"plugins":{}}');

    var running = true;
    final service = AntigravityPluginSyncService(
      loadConfig: () async => configured,
      pluginsDirProvider: () => pluginsDir.path,
      cacheDirProvider: () => cacheDir.path,
      configLayoutProvider: () => layout,
      processDetector: AntigravityProcessDetector(
        detectFn: () async => AntigravityRuntimeStatus(isRunning: running),
      ),
      enableAutoApplyOnExit: false,
    );
    await service.initialize();

    final whileRunning = await service.applyFromCache(deferColdWhenRunning: true);
    expect(whileRunning.ok, isTrue, reason: whileRunning.message);
    // Hot plugin applied immediately
    expect(File(p.join(pluginsDir.path, 'hot-skills', 'plugin.json')).existsSync(), isTrue);
    // Cold plugin and config.json deferred
    expect(File(p.join(pluginsDir.path, 'cold-mcp', 'plugin.json')).existsSync(), isFalse);
    expect(service.hasPendingColdApply, isTrue);
    expect(
      service.pendingColdItems.map((e) => e.id),
      containsAll(['cold-mcp', 'config.json']),
    );

    // Once Antigravity exits, re-applying finishes cold items and clears pending list
    running = false;
    final afterExit = await service.applyFromCache(deferColdWhenRunning: true);
    expect(afterExit.ok, isTrue, reason: afterExit.message);
    expect(File(p.join(pluginsDir.path, 'cold-mcp', 'plugin.json')).existsSync(), isTrue);
    expect(File(layout.configJsonPath).readAsStringSync(), contains('cold-mcp'));
    expect(service.hasPendingColdApply, isFalse);
  });

  test('结构化失败原因诊断：精准暴露文件占用错误码与原因', () async {
    final temp = await Directory.systemTemp.createTemp('ag_plugin_diag_');
    addTearDown(() async => temp.delete(recursive: true));

    final src = Directory(p.join(temp.path, 'src'))..createSync();
    final dst = Directory(p.join(temp.path, 'dst'))..createSync();
    File(p.join(src.path, 'server.mjs')).writeAsStringSync('console.log(1);');

    final plan = await AntigravityDiffSync.computeDirectoryDiff(
      sourceDir: src.path,
      targetDir: dst.path,
      isExcluded: (_, {required isDirectory}) => false,
    );
    final report = await AntigravityDiffSync.applyDirectoryDiff(
      sourceDir: src.path,
      targetDir: dst.path,
      plan: plan,
      itemLabel: 'bat-runner',
      antigravityRunning: true,
      copyFileFn: (_, _) async {
        throw const FileSystemException(
          'The process cannot access the file',
          'server.mjs',
          OSError('Sharing violation', 32),
        );
      },
    );

    expect(report.ok, isFalse);
    expect(report.failures.length, 1);
    expect(report.failures.first, contains('bat-runner/server.mjs'));
    expect(report.failures.first, contains('Win32 error 32'));
    expect(report.failures.first, contains('Antigravity 正在运行'));
  });

  test('平滑重启并应用：支持成功关停-写入-拉起与超时安全取消', () async {
    final temp = await Directory.systemTemp.createTemp('ag_plugin_restart_');
    addTearDown(() async => temp.delete(recursive: true));

    final pluginsDir = Directory(p.join(temp.path, 'plugins'))..createSync();
    final cacheDir = Directory(p.join(temp.path, 'cache'))..createSync();
    final coldCache = Directory(p.join(cacheDir.path, 'cold-mcp'))..createSync();
    File(p.join(coldCache.path, 'plugin.json')).writeAsStringSync('{"name":"cold-mcp"}');
    File(p.join(coldCache.path, 'mcp_config.json')).writeAsStringSync('{"mcpServers":{}}');

    // Case 1: close timeout -> aborts without writing
    final timeoutService = AntigravityPluginSyncService(
      loadConfig: () async => configured,
      pluginsDirProvider: () => pluginsDir.path,
      cacheDirProvider: () => cacheDir.path,
      processDetector: AntigravityProcessDetector(
        detectFn: () async => const AntigravityRuntimeStatus(
          isRunning: true,
          pids: [111],
          executablePath: 'Antigravity.exe',
        ),
        requestGracefulCloseFn: () async => true,
        pollInterval: const Duration(milliseconds: 5),
        closeTimeout: const Duration(milliseconds: 15),
      ),
      enableAutoApplyOnExit: false,
    );
    await timeoutService.initialize();
    final timeoutRes = await timeoutService.restartAntigravityAndApply();
    expect(timeoutRes.ok, isFalse);
    expect(timeoutRes.message, contains('未在'));
    expect(File(p.join(pluginsDir.path, 'cold-mcp', 'plugin.json')).existsSync(), isFalse);

    // Case 2: graceful close succeeds -> writes cold plugin and relaunches
    var isRunning = true;
    var launchedPath = '';
    final okService = AntigravityPluginSyncService(
      loadConfig: () async => configured,
      pluginsDirProvider: () => pluginsDir.path,
      cacheDirProvider: () => cacheDir.path,
      processDetector: AntigravityProcessDetector(
        detectFn: () async => AntigravityRuntimeStatus(
          isRunning: isRunning,
          pids: isRunning ? const [222] : const [],
          executablePath: 'Antigravity.exe',
        ),
        requestGracefulCloseFn: () async {
          isRunning = false;
          return true;
        },
        launchFn: (exe) async {
          launchedPath = exe;
          return true;
        },
        pollInterval: const Duration(milliseconds: 5),
        closeTimeout: const Duration(milliseconds: 50),
      ),
      enableAutoApplyOnExit: false,
    );
    await okService.initialize();
    final okRes = await okService.restartAntigravityAndApply();
    expect(okRes.ok, isTrue, reason: okRes.message);
    expect(launchedPath, 'Antigravity.exe');
    expect(File(p.join(pluginsDir.path, 'cold-mcp', 'plugin.json')).existsSync(), isTrue);
    expect(okRes.message, contains('已自动重启 Antigravity'));
  });

  test('缓存与已保留插件无变动但本地存在多余插件时仍会执行清理，空缓存保护不误删', () async {
    final temp = await Directory.systemTemp.createTemp('ag_plugin_prune_');
    addTearDown(() async => temp.delete(recursive: true));

    final pluginsDir = Directory(p.join(temp.path, 'plugins'))..createSync();
    final cacheDir = Directory(p.join(temp.path, 'cache'))..createSync();

    // Case 1: Empty cache guard must keep local plugins intact.
    final liveKeep = Directory(p.join(pluginsDir.path, 'keep-me'))..createSync();
    File(p.join(liveKeep.path, 'plugin.json')).writeAsStringSync('{"name":"keep-me"}');

    final emptyService = AntigravityPluginSyncService(
      loadConfig: () async => configured,
      pluginsDirProvider: () => pluginsDir.path,
      cacheDirProvider: () => cacheDir.path,
    );
    await emptyService.initialize();
    final emptyRes = await emptyService.applyFromCache();
    expect(emptyRes.ok, isTrue);
    expect(Directory(p.join(pluginsDir.path, 'keep-me')).existsSync(), isTrue);

    // Case 2: Identical cached plugin + extra local plugin -> deletes extra plugin without skipping.
    final cachedKeep = Directory(p.join(cacheDir.path, 'keep-me'))..createSync();
    File(p.join(cachedKeep.path, 'plugin.json')).writeAsStringSync('{"name":"keep-me"}');
    final liveExtra = Directory(p.join(pluginsDir.path, 'extra-plugin'))..createSync();
    File(p.join(liveExtra.path, 'plugin.json')).writeAsStringSync('{"name":"extra-plugin"}');

    final res = await emptyService.applyFromCache();
    expect(res.ok, isTrue, reason: res.message);
    expect(Directory(p.join(pluginsDir.path, 'keep-me')).existsSync(), isTrue);
    expect(Directory(p.join(pluginsDir.path, 'extra-plugin')).existsSync(), isFalse);
    expect(res.message, contains('清理多余插件 1 个'));
  });

  test('运行中清理冷插件：保守模式暂缓并在退出后清理，直接模式暴露文件锁诊断', () async {
    final temp = await Directory.systemTemp.createTemp('ag_plugin_prune_cold_');
    addTearDown(() async => temp.delete(recursive: true));

    final pluginsDir = Directory(p.join(temp.path, 'plugins'))..createSync();
    final cacheDir = Directory(p.join(temp.path, 'cache'))..createSync();

    final cachedKeep = Directory(p.join(cacheDir.path, 'keep-me'))..createSync();
    File(p.join(cachedKeep.path, 'plugin.json')).writeAsStringSync('{"name":"keep-me"}');

    final extraCold = Directory(p.join(pluginsDir.path, 'extra-cold'))..createSync();
    File(p.join(extraCold.path, 'plugin.json')).writeAsStringSync('{"name":"extra-cold"}');
    File(p.join(extraCold.path, 'mcp_config.json')).writeAsStringSync('{"mcpServers":{}}');

    // Part 1: deferColdWhenRunning: true defers deletion until Antigravity exits.
    var running = true;
    final deferredService = AntigravityPluginSyncService(
      loadConfig: () async => configured,
      pluginsDirProvider: () => pluginsDir.path,
      cacheDirProvider: () => cacheDir.path,
      processDetector: AntigravityProcessDetector(
        detectFn: () async => AntigravityRuntimeStatus(isRunning: running),
      ),
      enableAutoApplyOnExit: false,
    );
    await deferredService.initialize();

    final whileRunning = await deferredService.applyFromCache(deferColdWhenRunning: true);
    expect(whileRunning.ok, isTrue, reason: whileRunning.message);
    expect(Directory(extraCold.path).existsSync(), isTrue);
    expect(deferredService.hasPendingColdApply, isTrue);
    expect(deferredService.pendingColdItems.map((e) => e.id), contains('delete:extra-cold'));

    running = false;
    final afterExit = await deferredService.applyFromCache(deferColdWhenRunning: true);
    expect(afterExit.ok, isTrue, reason: afterExit.message);
    expect(Directory(extraCold.path).existsSync(), isFalse);
    expect(deferredService.hasPendingColdApply, isFalse);

    // Part 2: deferColdWhenRunning: false surfaces lock error into pending & failureReasons.
    Directory(extraCold.path).createSync(recursive: true);
    File(p.join(extraCold.path, 'plugin.json')).writeAsStringSync('{"name":"extra-cold"}');
    File(p.join(extraCold.path, 'mcp_config.json')).writeAsStringSync('{"mcpServers":{}}');

    final lockService = AntigravityPluginSyncService(
      loadConfig: () async => configured,
      pluginsDirProvider: () => pluginsDir.path,
      cacheDirProvider: () => cacheDir.path,
      processDetector: AntigravityProcessDetector(
        detectFn: () async => const AntigravityRuntimeStatus(isRunning: true),
      ),
      enableAutoApplyOnExit: false,
      deleteDirectoryFn: (_) async {
        throw const FileSystemException(
          'The process cannot access the file',
          'extra-cold',
          OSError('Sharing violation', 32),
        );
      },
    );
    await lockService.initialize();

    final lockRes = await lockService.applyFromCache(deferColdWhenRunning: false);
    expect(lockRes.ok, isFalse);
    expect(lockService.lastFailureReasons, isNotEmpty);
    expect(lockService.lastFailureReasons.first, contains('Win32 error 32'));
    expect(lockService.pendingColdItems.map((e) => e.id), contains('delete:extra-cold'));
  });

  test('缓存 .antigravity-config 缺失 sidecars/plugin_data 子目录时也会清理本地非排除陈旧文件并保护凭据与二进制', () async {
    final temp = await Directory.systemTemp.createTemp('ag_cfg_prune_');
    addTearDown(() async => temp.delete(recursive: true));

    final root = p.join(temp.path, 'home');
    final layout = AntigravityConfigLayout(
      homeDir: root,
      configJsonPath: p.join(root, 'config', 'config.json'),
      sidecarsDir: p.join(root, 'config', 'sidecars'),
      pluginDataDir: p.join(root, 'antigravity', 'plugin_data'),
    );

    final pluginsDir = Directory(p.join(temp.path, 'plugins'))..createSync();
    final cacheDir = Directory(p.join(temp.path, 'cache'))..createSync();
    final cachedCfgDir = Directory(p.join(cacheDir.path, AntigravityConfigSync.bundleDirName))
      ..createSync(recursive: true);
    File(p.join(cachedCfgDir.path, 'config.json')).writeAsStringSync('{"plugins":{}}');

    File(layout.configJsonPath)
      ..parent.createSync(recursive: true)
      ..writeAsStringSync('{"plugins":{}}');
    Directory(layout.sidecarsDir).createSync(recursive: true);
    final staleSidecar = File(p.join(layout.sidecarsDir, 'stale.json'))
      ..writeAsStringSync('{}');
    Directory(p.join(layout.pluginDataDir, 'agy-powertools')).createSync(recursive: true);
    final staleData = File(p.join(layout.pluginDataDir, 'agy-powertools', 'settings.json'))
      ..writeAsStringSync('{}');
    final keepAccounts = File(p.join(layout.pluginDataDir, 'agy-powertools', 'accounts.json'))
      ..writeAsStringSync('{"secret":1}');
    final keepExe = File(p.join(layout.pluginDataDir, 'gdocs', 'bin', 'gdocs.exe'))
      ..parent.createSync(recursive: true)
      ..writeAsStringSync('exe');

    final service = AntigravityPluginSyncService(
      loadConfig: () async => configured,
      pluginsDirProvider: () => pluginsDir.path,
      cacheDirProvider: () => cacheDir.path,
      configLayoutProvider: () => layout,
    );
    await service.initialize();

    final res = await service.applyFromCache();
    expect(res.ok, isTrue, reason: res.message);
    expect(staleSidecar.existsSync(), isFalse);
    expect(staleData.existsSync(), isFalse);
    expect(keepAccounts.existsSync(), isTrue);
    expect(keepExe.existsSync(), isTrue);
  });

  test('P0-03 .syncignore 在上传/应用全链路生效且支持 ./ 与 ! 取反，复制失败时不执行 npm install', () async {
    final temp = await Directory.systemTemp.createTemp('ag_syncignore_p003_');
    addTearDown(() async => temp.delete(recursive: true));

    final aPlugins = Directory(p.join(temp.path, 'a_plugins'))..createSync();
    final aCache = Directory(p.join(temp.path, 'a_cache'))..createSync();
    final bPlugins = Directory(p.join(temp.path, 'b_plugins'))..createSync();
    final bCache = Directory(p.join(temp.path, 'b_cache'))..createSync();

    final aDemo = Directory(p.join(aPlugins.path, 'demo'))..createSync();
    File(p.join(aDemo.path, 'plugin.json')).writeAsStringSync('{"name":"demo"}');
    File(p.join(aDemo.path, 'package.json')).writeAsStringSync('{"name":"demo"}');
    File(p.join(aDemo.path, '.syncignore')).writeAsStringSync(
      './local-only.txt\n*.tmpnote\n!keep.tmpnote\n',
    );
    File(p.join(aDemo.path, 'local-only.txt')).writeAsStringSync('secret-local');
    File(p.join(aDemo.path, 'drop.tmpnote')).writeAsStringSync('ignore-me');
    File(p.join(aDemo.path, 'keep.tmpnote')).writeAsStringSync('sync-me');

    final transfer = _InMemoryZipTransfer();
    final svcA = AntigravityPluginSyncService(
      loadConfig: () async => configured,
      pluginsDirProvider: () => aPlugins.path,
      cacheDirProvider: () => aCache.path,
      zipTransfer: transfer,
    );
    await svcA.initialize();
    final pushRes = await svcA.pushToWebDav();
    expect(pushRes.ok, isTrue, reason: pushRes.message);

    // Pre-create ignored local-only file on B and ensure apply does not delete it
    final bDemo = Directory(p.join(bPlugins.path, 'demo'))..createSync();
    File(p.join(bDemo.path, 'local-only.txt')).writeAsStringSync('b-keep');
    File(p.join(bDemo.path, 'drop.tmpnote')).writeAsStringSync('b-keep-tmp');

    var npmCalls = 0;
    final svcB = AntigravityPluginSyncService(
      loadConfig: () async => configured,
      pluginsDirProvider: () => bPlugins.path,
      cacheDirProvider: () => bCache.path,
      zipTransfer: transfer,
      depsInstaller: AntigravityPluginDeps(
        runner: (exe, args, cwd) async {
          npmCalls += 1;
          return (exitCode: 0, stderr: '');
        },
      ),
    );
    await svcB.initialize();
    expect((await svcB.pullFromWebDav()).ok, isTrue);
    expect(
      File(p.join(bCache.path, 'demo', 'local-only.txt')).existsSync(),
      isFalse,
    );
    expect(
      File(p.join(bCache.path, 'demo', 'drop.tmpnote')).existsSync(),
      isFalse,
    );
    expect(
      File(p.join(bCache.path, 'demo', 'keep.tmpnote')).existsSync(),
      isTrue,
    );

    expect((await svcB.applyFromCache()).ok, isTrue);
    expect(File(p.join(bDemo.path, 'local-only.txt')).readAsStringSync(), 'b-keep');
    expect(File(p.join(bDemo.path, 'drop.tmpnote')).readAsStringSync(), 'b-keep-tmp');
    expect(File(p.join(bDemo.path, 'keep.tmpnote')).readAsStringSync(), 'sync-me');
    expect(npmCalls, 1);

    // Failure during file apply must skip npm install.
    final failTarget = Directory(p.join(temp.path, 'fail_plugins'))..createSync();
    final failDemo = Directory(p.join(failTarget.path, 'demo'))..createSync();
    final outside = Directory(p.join(temp.path, 'outside_p003'))..createSync();
    final linkPath = p.join(failDemo.path, 'plugin.json');
    if (Platform.isWindows) {
      await Process.run('cmd', ['/c', 'mklink', '/J', linkPath, outside.path]);
    } else {
      await Link(linkPath).create(outside.path);
    }
    var failNpmCalls = 0;
    final svcFail = AntigravityPluginSyncService(
      loadConfig: () async => configured,
      pluginsDirProvider: () => failTarget.path,
      cacheDirProvider: () => bCache.path,
      zipTransfer: transfer,
      depsInstaller: AntigravityPluginDeps(
        runner: (exe, args, cwd) async {
          failNpmCalls += 1;
          return (exitCode: 0, stderr: '');
        },
      ),
    );
    await svcFail.initialize();
    final failRes = await svcFail.applyFromCache();
    expect(failRes.ok, isFalse);
    expect(failNpmCalls, 0);
  });

  test('P1-03 computePluginDirectoryDiffAndCold 与 scanExtraPluginsAndCold 单遍完成差异与冷热判定', () async {
    final temp = await Directory.systemTemp.createTemp('ag_plugin_iso_diff_');
    addTearDown(() async => temp.delete(recursive: true));

    final src = Directory(p.join(temp.path, 'src_plugin'))..createSync();
    final dst = Directory(p.join(temp.path, 'dst_plugin'))..createSync();
    File(p.join(src.path, 'index.js')).writeAsStringSync('console.log(2);');
    File(p.join(src.path, 'sidecars', 'worker.js'))
      ..createSync(recursive: true)
      ..writeAsStringSync('// worker');
    File(p.join(dst.path, 'index.js')).writeAsStringSync('console.log(1);');
    File(p.join(dst.path, 'stale.js')).writeAsStringSync('// stale');

    final res = await AntigravityDiffSync.computePluginDirectoryDiffAndCold(
      sourceDir: src.path,
      targetDir: dst.path,
      useSyncIgnore: true,
    );
    expect(res.isCold, isTrue);
    expect(res.diff.toWrite, contains('index.js'));
    expect(res.diff.toWrite, contains('sidecars/worker.js'));
    expect(res.diff.toDelete, ['stale.js']);

    final pluginsRoot = Directory(p.join(temp.path, 'plugins_root'))
      ..createSync();
    File(p.join(pluginsRoot.path, 'kept', 'plugin.json'))
      ..createSync(recursive: true)
      ..writeAsStringSync('{}');
    File(p.join(pluginsRoot.path, 'extra-hot', 'plugin.json'))
      ..createSync(recursive: true)
      ..writeAsStringSync('{}');
    File(p.join(pluginsRoot.path, 'extra-cold', 'native.dll'))
      ..createSync(recursive: true)
      ..writeAsBytesSync([1, 2, 3]);

    final extras = await AntigravityDiffSync.scanExtraPluginsAndCold(
      pluginsDir: pluginsRoot.path,
      cachedDirNames: {'kept'},
      titlesByDir: {'extra-hot': 'Hot Extra'},
    );
    expect(extras.length, 2);
    final byDir = {for (final e in extras) e.dirName: e};
    expect(byDir['extra-hot']!.title, 'Hot Extra');
    expect(byDir['extra-hot']!.isCold, isFalse);
    expect(byDir['extra-cold']!.isCold, isTrue);
  });
}

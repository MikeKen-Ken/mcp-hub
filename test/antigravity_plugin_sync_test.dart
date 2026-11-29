import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:mcp_hub/features/antigravity_plugins/antigravity_plugins.dart';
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
}

import 'dart:async';
import 'dart:convert';
import 'dart:io' as io;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:mcp_hub/features/antigravity_plugins/antigravity_plugins.dart';
import 'package:mcp_hub/features/hub_configuration/hub_configuration_result.dart';
import 'package:mcp_hub/features/skill_sync/skill_sync_result.dart';
import 'package:mcp_hub/features/skill_sync/skill_webdav_folder_sync.dart';
import 'package:mcp_hub/webdav/catalog_sync_base_store.dart';
import 'package:mcp_hub/webdav/catalog_sync_document.dart';
import 'package:mcp_hub/webdav/package_sync_state_store.dart';
import 'package:mcp_hub/webdav/webdav_config.dart';
import 'package:mcp_hub/webdav/webdav_sync_service.dart';
import 'package:mcp_hub/webdav/webdav_zip_transfer.dart';
import 'package:mcp_hub/webdav/zip_directory_codec.dart';
import 'package:mcp_hub/webdav/zip_package_meta.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:webdav_client/webdav_client.dart' as wd;

class _FakeWebDavClient implements wd.Client {
  _FakeWebDavClient(this.files);

  final Map<String, ({Uint8List bytes, String etag, DateTime mTime})> files;
  int readDirCalls = 0;
  int mkdirAllCalls = 0;
  int writeCalls = 0;
  int readCalls = 0;

  @override
  Future<List<wd.File>> readDir(String path, [Object? cancelToken]) async {
    readDirCalls += 1;
    await Future<void>.delayed(const Duration(milliseconds: 10));
    final normDir = path.replaceAll('\\', '/').replaceAll(RegExp(r'/+$'), '');
    final prefix = normDir == '/' ? '/' : '$normDir/';
    final out = <wd.File>[];
    for (final entry in files.entries) {
      if (!entry.key.startsWith(prefix)) continue;
      final rest = entry.key.substring(prefix.length);
      if (rest.contains('/')) continue;
      out.add(
        wd.File(
          name: rest,
          path: entry.key,
          isDir: false,
          size: entry.value.bytes.length,
          eTag: entry.value.etag,
          mTime: entry.value.mTime,
        ),
      );
    }
    return out;
  }

  @override
  Future<void> mkdirAll(String path, [Object? cancelToken]) async {
    mkdirAllCalls += 1;
  }

  @override
  Future<void> write(
    String path,
    Uint8List data, {
    void Function(int count, int total)? onProgress,
    Object? cancelToken,
  }) async {
    writeCalls += 1;
    final rev = (files[path]?.etag.hashCode ?? 0) + writeCalls;
    files[path] = (
      bytes: Uint8List.fromList(data),
      etag: '"etag-$rev-${data.length}"',
      mTime: DateTime.now().toUtc(),
    );
  }

  @override
  Future<List<int>> read(
    String path, {
    void Function(int count, int total)? onProgress,
    Object? cancelToken,
  }) async {
    readCalls += 1;
    final found = files[path];
    if (found == null) {
      throw Exception('404 Not Found: $path');
    }
    return found.bytes;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _InstrumentedTransfer extends WebDavZipTransfer {
  _InstrumentedTransfer(this.fakeClient);

  final _FakeWebDavClient fakeClient;
  int uploadBytesCount = 0;
  int downloadBytesCount = 0;

  @override
  wd.Client? clientFor(WebDavConfig config) =>
      config.isConfigured ? fakeClient : null;

  @override
  Future<void> uploadBytes({
    required wd.Client client,
    required Uint8List bytes,
    required String remotePath,
  }) async {
    uploadBytesCount += 1;
    await super.uploadBytes(client: client, bytes: bytes, remotePath: remotePath);
  }

  @override
  Future<Uint8List?> downloadBytes({
    required wd.Client client,
    required String remotePath,
  }) async {
    downloadBytesCount += 1;
    return super.downloadBytes(client: client, remotePath: remotePath);
  }
}

void main() {
  const cfg = WebDavConfig(
    enabled: true,
    serverUrl: 'https://dav.example.com/',
    username: 'u',
    password: 'p',
    remotePath: '/AgentHub',
    autoSync: false,
    autoPull: false,
    pollIntervalSeconds: WebDavConfig.defaultPollIntervalSeconds,
    pushDebounceSeconds: WebDavConfig.defaultPushDebounceSeconds,
  );

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  test('WebDavZipTransfer 复用 Client、去重并发 PROPFIND 并缓存 MKCOL', () async {
    final transfer = WebDavZipTransfer();
    final c1 = transfer.clientFor(cfg);
    final c2 = transfer.clientFor(cfg);
    expect(identical(c1, c2), isTrue);

    final c3 = transfer.clientFor(cfg.copyWith(password: 'p2'));
    expect(identical(c1, c3), isFalse);

    final fake = _FakeWebDavClient({
      '/AgentHub/catalog.zip': (
        bytes: Uint8List.fromList([1, 2]),
        etag: '"e1"',
        mTime: DateTime.utc(2026, 1, 1),
      ),
      '/AgentHub/skills.zip': (
        bytes: Uint8List.fromList([1, 2, 3]),
        etag: '"e2"',
        mTime: DateTime.utc(2026, 1, 2),
      ),
    });

    // Concurrent readRemoteStat on the same directory should fire only 1 readDir.
    final stats = await Future.wait([
      transfer.readRemoteStat(client: fake, remotePath: '/AgentHub/catalog.zip'),
      transfer.readRemoteStat(client: fake, remotePath: '/AgentHub/skills.zip'),
      transfer.readRemoteStat(client: fake, remotePath: '/AgentHub/rules.zip'),
      transfer.readRemoteStat(client: fake, remotePath: '/AgentHub/commands.zip'),
    ]);
    expect(fake.readDirCalls, 1);
    expect(stats[0]?.eTag, '"e1"');
    expect(stats[1]?.size, 3);
    expect(stats[2], isNull);

    // Subsequent call within TTL hits memory cache.
    await transfer.readRemoteStat(client: fake, remotePath: '/AgentHub/catalog.zip');
    expect(fake.readDirCalls, 1);

    // Repeated uploadBytes in the same dir only runs mkdirAll once.
    await transfer.uploadBytes(
      client: fake,
      bytes: Uint8List.fromList([9, 8]),
      remotePath: '/AgentHub/a.zip',
    );
    await transfer.uploadBytes(
      client: fake,
      bytes: Uint8List.fromList([7, 6]),
      remotePath: '/AgentHub/b.zip',
    );
    expect(fake.mkdirAllCalls, 1);
    expect(fake.writeCalls, 2);
  });

  test('ZipDirectoryCodec 单次解码提取元数据与内容且哈希不受输入顺序影响', () async {
    final temp = await io.Directory.systemTemp.createTemp('zip_accel_codec_');
    addTearDown(() async => temp.delete(recursive: true));

    final src = io.Directory(p.join(temp.path, 'src'))..createSync();
    io.File(p.join(src.path, 'a.txt')).writeAsStringSync('alpha');
    io.File(p.join(src.path, 'sub', 'b.txt'))
      ..createSync(recursive: true)
      ..writeAsStringSync('beta');

    const codec = ZipDirectoryCodec();
    final uploadedAt = DateTime.utc(2026, 12, 6, 10, 0);
    final packed = await codec.packDirectoryToBytes(
      sourceDir: src.path,
      extraEntries: {
        ZipPackageMeta.entryName: ZipPackageMeta(uploadedAt: uploadedAt).toUtf8Json(),
      },
    );
    expect(packed.fileCount, 2);

    final out = io.Directory(p.join(temp.path, 'out'));
    final extracted = await codec.extractBytesWithMeta(
      zipBytes: packed.bytes,
      targetDir: out.path,
      wipeTarget: true,
    );
    expect(extracted.fileCount, 2);
    expect(extracted.meta?.uploadedAt.toUtc(), uploadedAt);
    expect(io.File(p.join(out.path, 'a.txt')).readAsStringSync(), 'alpha');
    expect(
      io.File(p.join(out.path, ZipPackageMeta.entryName)).existsSync(),
      isFalse,
    );

    final h1 = await codec.computeEntriesHash([
      ZipSourceEntry(relativePath: 'b.txt', bytes: Uint8List.fromList([2])),
      ZipSourceEntry(relativePath: 'a.txt', bytes: Uint8List.fromList([1])),
    ]);
    final h2 = await codec.computeEntriesHash([
      ZipSourceEntry(relativePath: 'a.txt', bytes: Uint8List.fromList([1])),
      ZipSourceEntry(relativePath: 'b.txt', bytes: Uint8List.fromList([2])),
    ]);
    final h3 = await codec.computeEntriesHash([
      ZipSourceEntry(relativePath: 'a.txt', bytes: Uint8List.fromList([9])),
      ZipSourceEntry(relativePath: 'b.txt', bytes: Uint8List.fromList([2])),
    ]);
    expect(h1, h2);
    expect(h1, isNot(h3));
  });

  test('WebDavSyncService 增量跳过：无变动跳过上传与轮询下载，有变动正常传输', () async {
    final temp = await io.Directory.systemTemp.createTemp('catalog_skip_');
    addTearDown(() async => temp.delete(recursive: true));

    final fake = _FakeWebDavClient({});
    final transfer = _InstrumentedTransfer(fake);
    final stateStore = PackageSyncStateStore();
    var localDoc = const CatalogSyncDocument(
      servers: [
        SyncableServer(
          id: 's1',
          name: 'Server 1',
          transport: 'stdio',
          updatedAt: 100,
          command: 'npx',
        ),
      ],
      updatedAt: 100,
    );

    final service = WebDavSyncService(
      loadConfig: () async => cfg,
      loadLocalDocument: () async => localDoc,
      applyDocument: (doc) async => localDoc = doc,
      baseStore: CatalogSyncBaseStore(
        pathProvider: () => p.join(temp.path, 'base.json'),
      ),
      zipTransfer: transfer,
      syncStateStore: stateStore,
    );
    addTearDown(service.dispose);

    await service.pushNow();
    expect(transfer.uploadBytesCount, 1);
    expect(service.lastOpSkipped, isFalse);

    // Second push with unchanged catalog and unchanged remote ETag skips upload.
    await service.pushNow();
    expect(transfer.uploadBytesCount, 1);
    expect(service.lastOpSkipped, isTrue);

    // Background merge polling with unchanged remote & local skips download.
    await service.mergeNow(automatic: true);
    expect(transfer.downloadBytesCount, 0);
    expect(service.lastOpSkipped, isTrue);

    // Modifying local catalog triggers upload.
    localDoc = const CatalogSyncDocument(
      servers: [
        SyncableServer(
          id: 's1',
          name: 'Server 1 Updated',
          transport: 'stdio',
          updatedAt: 200,
          command: 'npx',
        ),
      ],
      updatedAt: 200,
    );
    await service.pushNow();
    expect(transfer.uploadBytesCount, 2);
    expect(service.lastOpSkipped, isFalse);
  });

  test('SkillWebDavFolderSync 增量跳过未改动上传与下载，缓存被清空时自动重新下载', () async {
    final temp = await io.Directory.systemTemp.createTemp('skill_skip_');
    addTearDown(() async => temp.delete(recursive: true));

    final localDir = io.Directory(p.join(temp.path, 'local_skills'))..createSync();
    io.File(p.join(localDir.path, 's1', 'SKILL.md'))
      ..createSync(recursive: true)
      ..writeAsStringSync('# skill 1');
    final cacheDir = io.Directory(p.join(temp.path, 'cache_skills'));

    final fake = _FakeWebDavClient({});
    final transfer = _InstrumentedTransfer(fake);
    final stateStore = PackageSyncStateStore();
    final folderSync = SkillWebDavFolderSync(
      zipTransfer: transfer,
      syncStateStore: stateStore,
    );
    final client = transfer.clientFor(cfg)!;

    final push1 = await folderSync.pushFolderDetailed(
      client: client,
      config: cfg,
      resourceWireName: 'skills',
      localDir: localDir.path,
    );
    expect(push1.skipped, isFalse);
    expect(transfer.uploadBytesCount, 1);

    final push2 = await folderSync.pushFolderDetailed(
      client: client,
      config: cfg,
      resourceWireName: 'skills',
      localDir: localDir.path,
    );
    expect(push2.skipped, isTrue);
    expect(transfer.uploadBytesCount, 1);

    // Edit file -> uploads again.
    io.File(p.join(localDir.path, 's1', 'SKILL.md')).writeAsStringSync('# skill v2');
    final push3 = await folderSync.pushFolderDetailed(
      client: client,
      config: cfg,
      resourceWireName: 'skills',
      localDir: localDir.path,
    );
    expect(push3.skipped, isFalse);
    expect(transfer.uploadBytesCount, 2);

    // Pull to cache: 1st downloads, 2nd skips, wiping cache triggers re-download.
    final pull1 = await folderSync.pullFolder(
      client: client,
      config: cfg,
      resourceWireName: 'skills',
      targetWireName: 'cursor',
      localDir: cacheDir.path,
    );
    expect(pull1.skipped, isFalse);
    expect(transfer.downloadBytesCount, 1);

    final pull2 = await folderSync.pullFolder(
      client: client,
      config: cfg,
      resourceWireName: 'skills',
      targetWireName: 'cursor',
      localDir: cacheDir.path,
    );
    expect(pull2.skipped, isTrue);
    expect(transfer.downloadBytesCount, 1);

    await cacheDir.delete(recursive: true);
    final pull3 = await folderSync.pullFolder(
      client: client,
      config: cfg,
      resourceWireName: 'skills',
      targetWireName: 'cursor',
      localDir: cacheDir.path,
    );
    expect(pull3.skipped, isFalse);
    expect(transfer.downloadBytesCount, 2);
  });

  test('AntigravityPluginSyncService 增量跳过未改动插件包的上传与下载', () async {
    final temp = await io.Directory.systemTemp.createTemp('ag_skip_');
    addTearDown(() async => temp.delete(recursive: true));

    final pluginsDir = io.Directory(p.join(temp.path, 'plugins'))..createSync();
    final cacheDir = io.Directory(p.join(temp.path, 'cache'))..createSync();
    final p1 = io.Directory(p.join(pluginsDir.path, 'my-plugin'))..createSync();
    io.File(p.join(p1.path, 'plugin.json')).writeAsStringSync(
      jsonEncode({'name': 'my-plugin', 'version': '1.0.0'}),
    );

    final fake = _FakeWebDavClient({});
    final transfer = _InstrumentedTransfer(fake);
    final stateStore = PackageSyncStateStore();
    final service = AntigravityPluginSyncService(
      loadConfig: () async => cfg,
      pluginsDirProvider: () => pluginsDir.path,
      cacheDirProvider: () => cacheDir.path,
      zipTransfer: transfer,
      syncStateStore: stateStore,
    );
    await service.initialize();

    final push1 = await service.pushToWebDav();
    expect(push1.ok, isTrue);
    expect(transfer.uploadBytesCount, 1);

    final push2 = await service.pushToWebDav();
    expect(push2.ok, isTrue);
    expect(transfer.uploadBytesCount, 1);
    expect(push2.message, contains('跳过'));

    final pull1 = await service.pullFromWebDav();
    expect(pull1.ok, isTrue);
    expect(transfer.downloadBytesCount, 1);

    final pull2 = await service.pullFromWebDav();
    expect(pull2.ok, isTrue);
    expect(transfer.downloadBytesCount, 1);
    expect(pull2.message, contains('跳过'));

    // Adding a local-only plugin + merge keeps local addition in cache;
    // a subsequent pullFromWebDav must NOT falsely skip and must restore pure remote.
    final localExtra = io.Directory(p.join(pluginsDir.path, 'local-only'))
      ..createSync();
    io.File(p.join(localExtra.path, 'plugin.json')).writeAsStringSync(
      jsonEncode({'name': 'local-only'}),
    );
    final mergeRes = await service.mergeFromWebDav();
    expect(mergeRes.ok, isTrue);
    expect(
      io.Directory(p.join(cacheDir.path, 'local-only')).existsSync(),
      isTrue,
    );

    final pullAfterMerge = await service.pullFromWebDav();
    expect(pullAfterMerge.ok, isTrue);
    expect(transfer.downloadBytesCount, 2);
    expect(
      io.Directory(p.join(cacheDir.path, 'local-only')).existsSync(),
      isFalse,
    );
  });

  test('runHubConfigurationPacks 并发执行 Catalog 与 Folders', () async {
    final catalogStarted = Completer<void>();
    final foldersStarted = Completer<void>();
    final releaseBoth = Completer<void>();

    final future = runHubConfigurationPacks(
      catalog: () async {
        catalogStarted.complete();
        await foldersStarted.future.timeout(const Duration(seconds: 2));
        await releaseBoth.future;
        return (ok: true, message: 'Catalog ok');
      },
      folders: () async {
        foldersStarted.complete();
        await catalogStarted.future.timeout(const Duration(seconds: 2));
        releaseBoth.complete();
        return const SkillSyncResult(ok: true, message: 'Folders ok');
      },
    );

    final result = await future;
    expect(result.ok, isTrue);
    expect(result.message, 'Catalog ok\nFolders ok');
  });
}

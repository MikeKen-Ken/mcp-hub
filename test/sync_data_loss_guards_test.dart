import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mcp_hub/features/config_backup/auto_config_backup_service.dart';
import 'package:mcp_hub/features/hub_configuration/client_resources.dart';
import 'package:mcp_hub/features/skill_sync/agent_resource_kind.dart';
import 'package:mcp_hub/features/skill_sync/cursor_hooks_bundle.dart';
import 'package:mcp_hub/features/skill_sync/skill_folder_copy.dart';
import 'package:mcp_hub/features/skill_sync/skill_sync_service.dart';
import 'package:mcp_hub/features/skill_sync/skill_target.dart';
import 'package:mcp_hub/features/skill_sync/skill_webdav_folder_sync.dart';
import 'package:mcp_hub/webdav/catalog_sync_document.dart';
import 'package:mcp_hub/webdav/catalog_sync_base_store.dart';
import 'package:mcp_hub/webdav/catalog_zip_codec.dart';
import 'package:mcp_hub/webdav/webdav_config.dart';
import 'package:mcp_hub/webdav/webdav_sync_service.dart';
import 'package:mcp_hub/webdav/webdav_zip_paths.dart';
import 'package:mcp_hub/webdav/webdav_zip_transfer.dart';
import 'package:mcp_hub/webdav/zip_directory_codec.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:webdav_client/webdav_client.dart' hide File;

class _StubWebDavClient implements Client {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _InMemoryCatalogTransfer extends WebDavZipTransfer {
  final Map<String, Uint8List> files = {};
  final Client _stubClient = _StubWebDavClient();

  @override
  Client? clientFor(WebDavConfig config) =>
      config.isConfigured ? _stubClient : null;

  @override
  Future<void> uploadBytes({
    required Client client,
    required Uint8List bytes,
    required String remotePath,
  }) async {
    files[remotePath] = Uint8List.fromList(bytes);
  }

  @override
  Future<void> uploadFile({
    required Client client,
    required String localPath,
    required String remotePath,
  }) async {
    files[remotePath] = await File(localPath).readAsBytes();
  }

  @override
  Future<Uint8List?> downloadBytes({
    required Client client,
    required String remotePath,
  }) async {
    final data = files[remotePath];
    if (data == null) return null;
    return Uint8List.fromList(data);
  }

  @override
  Future<RemoteFileStat?> readRemoteStat({
    required Client client,
    required String remotePath,
    bool forceRefresh = false,
  }) async => null;

  @override
  Future<DateTime?> readRemoteModifiedAt({
    required Client client,
    required String remotePath,
  }) async => null;
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  test('ZipDirectoryCodec 解压损坏压缩包时不删除已有目标目录', () async {
    final temp = await Directory.systemTemp.createTemp('zip_atomic_guard_');
    addTearDown(() async => temp.delete(recursive: true));

    final targetDir = Directory(p.join(temp.path, 'target'))..createSync();
    final keepFile = File(p.join(targetDir.path, 'important.md'))
      ..writeAsStringSync('keep me');

    await expectLater(
      const ZipDirectoryCodec().extractBytes(
        zipBytes: const [1, 2, 3, 4, 5, 6],
        targetDir: targetDir.path,
        wipeTarget: true,
      ),
      throwsA(anything),
    );

    expect(keepFile.existsSync(), isTrue);
    expect(keepFile.readAsStringSync(), 'keep me');
  });

  test('schedulePush 自动同步会先合并远端再上传，避免覆盖另一台电脑的新增 MCP', () async {
    final temp = await Directory.systemTemp.createTemp('autosync_merge_guard_');
    addTearDown(() async => temp.delete(recursive: true));

    const cfg = WebDavConfig(
      enabled: true,
      serverUrl: 'https://dav.example.com/',
      username: 'u',
      password: 'p',
      remotePath: '/AgentHub',
      autoSync: true,
      autoPull: false,
      pollIntervalSeconds: 60,
      pushDebounceSeconds: 0,
    );

    final transfer = _InMemoryCatalogTransfer();
    final codec = CatalogZipCodec();
    final baseZip = File(p.join(temp.path, 'remote_catalog.zip'));

    const remoteServer = SyncableServer(
      id: 'srv-from-pc-b',
      name: 'PC-B Server',
      transport: 'stdio',
      command: 'npx',
      updatedAt: 2000,
    );
    await codec.writeDocument(
      doc: const CatalogSyncDocument(servers: [remoteServer], updatedAt: 2000),
      zipPath: baseZip.path,
    );
    transfer.files[WebDavZipPaths.catalogZip(cfg)] = await baseZip.readAsBytes();

    const localServer = SyncableServer(
      id: 'srv-from-pc-a',
      name: 'PC-A Server',
      transport: 'stdio',
      command: 'node',
      updatedAt: 2500,
    );
    var currentLocal = const CatalogSyncDocument(
      servers: [localServer],
      updatedAt: 2500,
    );

    final sync = WebDavSyncService(
      loadConfig: () async => cfg,
      loadLocalDocument: () async => currentLocal,
      applyDocument: (doc) async => currentLocal = doc,
      baseStore: CatalogSyncBaseStore(
        pathProvider: () => p.join(temp.path, 'sync_base.json'),
      ),
      zipTransfer: transfer,
      catalogZip: codec,
    );
    addTearDown(sync.dispose);

    sync.schedulePush();
    await Future<void>.delayed(const Duration(milliseconds: 250));

    final ids = currentLocal.servers.map((s) => s.id).toSet();
    expect(ids, containsAll(['srv-from-pc-a', 'srv-from-pc-b']));

    final uploadedBytes = transfer.files[WebDavZipPaths.catalogZip(cfg)]!;
    final uploadedDoc = codec.decodeBytes(uploadedBytes);
    expect(
      uploadedDoc.servers.map((s) => s.id).toSet(),
      containsAll(['srv-from-pc-a', 'srv-from-pc-b']),
    );
  });

  test('SkillSyncService 合并后应用到 Antigravity 时保留本机尚未上传的本地 Skill', () async {
    final temp = await Directory.systemTemp.createTemp('skill_merge_seed_');
    addTearDown(() async => temp.delete(recursive: true));

    final localSkills = Directory(p.join(temp.path, 'local_agy_skills'))
      ..createSync();
    Directory(p.join(localSkills.path, 'local-only')).createSync();
    File(p.join(localSkills.path, 'local-only', 'SKILL.md')).writeAsStringSync('# local');
    final cacheSkills = Directory(p.join(temp.path, 'cache_agy_skills'))
      ..createSync();

    final remoteSrc = Directory(p.join(temp.path, 'remote_skills'))..createSync();
    Directory(p.join(remoteSrc.path, 'remote-only')).createSync();
    File(p.join(remoteSrc.path, 'remote-only', 'SKILL.md')).writeAsStringSync('# remote');
    final remoteZip = File(p.join(temp.path, 'skills.zip'));
    await const ZipDirectoryCodec().packDirectory(
      sourceDir: remoteSrc.path,
      zipPath: remoteZip.path,
    );

    const cfg = WebDavConfig(
      enabled: true,
      serverUrl: 'https://dav.example.com/',
      username: 'u',
      password: 'p',
      remotePath: '/AgentHub',
      autoSync: false,
      autoPull: false,
      pollIntervalSeconds: 60,
      pushDebounceSeconds: 5,
    );
    final transfer = _InMemoryCatalogTransfer();
    transfer.files[WebDavZipPaths.resourceZip(cfg, 'skills')] =
        await remoteZip.readAsBytes();

    final service = SkillSyncService(
      loadConfig: () async => cfg,
      folderSync: SkillWebDavFolderSync(zipTransfer: transfer),
      cachePathResolver: (_, _) => cacheSkills.path,
      deployPathResolver: (_, _) => localSkills.path,
    );

    final mergeRes = await service.mergeResourceFromWebDav(
      AgentResourceKind.skill,
      SkillTarget.antigravity,
    );
    expect(mergeRes.ok, isTrue, reason: mergeRes.message);

    final applyRes = await service.applyResourceFromCache(AgentResourceKind.skill);
    expect(applyRes.ok, isTrue, reason: applyRes.message);

    expect(File(p.join(localSkills.path, 'local-only', 'SKILL.md')).existsSync(), isTrue);
    expect(File(p.join(localSkills.path, 'remote-only', 'SKILL.md')).existsSync(), isTrue);
  });

  test('空缓存应用 Skill 与 Hook 时不清空非空正式目录', () async {
    final temp = await Directory.systemTemp.createTemp('empty_cache_guard_');
    addTearDown(() async => temp.delete(recursive: true));

    final officialSkills = Directory(p.join(temp.path, 'agy_skills'))
      ..createSync();
    final keepSkill = File(p.join(officialSkills.path, 'keep-me', 'SKILL.md'))
      ..createSync(recursive: true)
      ..writeAsStringSync('# keep');
    final emptySkillCache = Directory(p.join(temp.path, 'empty_skill_cache'))
      ..createSync();

    final service = SkillSyncService(
      loadConfig: () async => WebDavConfig.empty,
      cachePathResolver: (_, _) => emptySkillCache.path,
      deployPathResolver: (_, _) => officialSkills.path,
    );
    final res = await service.applyResourceFromCache(AgentResourceKind.skill);
    expect(res.ok, isTrue);
    expect(res.deployedFiles, 0);
    expect(res.message, contains('跳过应用'));
    expect(keepSkill.existsSync(), isTrue);

    final hooksCfg = Directory(p.join(temp.path, 'hooks_cfg'))..createSync();
    final hooksJson = File(p.join(hooksCfg.path, 'hooks.json'))
      ..writeAsStringSync('{"demo":{"enabled":true}}');
    final hookScript = File(p.join(hooksCfg.path, 'hooks', 'guard.mjs'))
      ..createSync(recursive: true)
      ..writeAsStringSync('// guard');
    final emptyHookCache = Directory(p.join(temp.path, 'empty_hook_cache'))
      ..createSync();

    final hookRes = await const CursorHooksBundle().applyToLayout(
      bundleDir: emptyHookCache.path,
      layout: CursorHooksLayout(configDirectory: hooksCfg.path),
    );
    expect(hookRes.copiedFiles, 0);
    expect(hookRes.deletedEntries, 0);
    expect(hooksJson.existsSync(), isTrue);
    expect(hookScript.existsSync(), isTrue);
  });

  test('待同步 tombstone 持久化后跨重启不复活已删除 MCP', () async {
    final temp = await Directory.systemTemp.createTemp('tombstone_persist_');
    addTearDown(() async => temp.delete(recursive: true));

    const cfg = WebDavConfig(
      enabled: true,
      serverUrl: 'https://dav.example.com/',
      username: 'u',
      password: 'p',
      remotePath: '/AgentHub',
      autoSync: false,
      autoPull: false,
      pollIntervalSeconds: 60,
      pushDebounceSeconds: 5,
    );

    final basePath = p.join(temp.path, 'sync_base.json');
    final baseStore = CatalogSyncBaseStore(pathProvider: () => basePath);
    const remoteServer = SyncableServer(
      id: 'deleted-srv',
      name: 'Deleted',
      transport: 'stdio',
      command: 'npx',
      updatedAt: 1000,
    );
    final baseDoc = const CatalogSyncDocument(
      servers: [remoteServer],
      updatedAt: 1000,
    );
    await baseStore.save(baseDoc);

    final codec = CatalogZipCodec();
    final transfer = _InMemoryCatalogTransfer();
    final remoteZip = File(p.join(temp.path, 'catalog.zip'));
    await codec.writeDocument(doc: baseDoc, zipPath: remoteZip.path);
    transfer.files[WebDavZipPaths.catalogZip(cfg)] = await remoteZip.readAsBytes();

    final first = WebDavSyncService(
      loadConfig: () async => cfg,
      loadLocalDocument: () async => CatalogSyncDocument.empty,
      applyDocument: (_) async {},
      baseStore: baseStore,
      zipTransfer: transfer,
      catalogZip: codec,
    );
    await first.rememberTombstoneAndPersist('deleted-srv');
    first.dispose();

    var applied = const CatalogSyncDocument(servers: [remoteServer], updatedAt: 0);
    final restarted = WebDavSyncService(
      loadConfig: () async => cfg,
      loadLocalDocument: () async => CatalogSyncDocument.empty,
      applyDocument: (doc) async => applied = doc,
      baseStore: CatalogSyncBaseStore(pathProvider: () => basePath),
      zipTransfer: transfer,
      catalogZip: codec,
    );
    addTearDown(restarted.dispose);
    await restarted.loadPendingTombstones();
    await restarted.mergeNow();

    expect(applied.servers, isEmpty);
  });

  test('syncNow 在 mergeNow 失败时不会继续执行 pushNow 覆写远端', () async {
    final temp = await Directory.systemTemp.createTemp('syncnow_abort_');
    addTearDown(() async => temp.delete(recursive: true));

    const cfg = WebDavConfig(
      enabled: true,
      serverUrl: 'https://dav.example.com/',
      username: 'u',
      password: 'p',
      remotePath: '/AgentHub',
      autoSync: false,
      autoPull: false,
      pollIntervalSeconds: 60,
      pushDebounceSeconds: 5,
    );

    final transfer = _FailingDownloadTransfer();
    final sync = WebDavSyncService(
      loadConfig: () async => cfg,
      loadLocalDocument: () async => const CatalogSyncDocument(
        servers: [
          SyncableServer(
            id: 'local',
            name: 'Local',
            transport: 'stdio',
            command: 'node',
            updatedAt: 5000,
          ),
        ],
        updatedAt: 5000,
      ),
      applyDocument: (_) async {},
      baseStore: CatalogSyncBaseStore(
        pathProvider: () => p.join(temp.path, 'sync_base.json'),
      ),
      zipTransfer: transfer,
    );
    addTearDown(sync.dispose);

    await sync.syncNow();
    expect(sync.status, CatalogSyncStatus.error);
    expect(transfer.uploadCount, 0);
  });

  test('手动 pullNow 等待在途自动 mergeNow 完成而非静默跳过报错', () async {
    final temp = await Directory.systemTemp.createTemp('manual_wait_auto_');
    addTearDown(() async => temp.delete(recursive: true));

    const cfg = WebDavConfig(
      enabled: true,
      serverUrl: 'https://dav.example.com/',
      username: 'u',
      password: 'p',
      remotePath: '/AgentHub',
      autoSync: false,
      autoPull: false,
      pollIntervalSeconds: 60,
      pushDebounceSeconds: 5,
    );

    final codec = CatalogZipCodec();
    final remoteZip = File(p.join(temp.path, 'catalog.zip'));
    await codec.writeDocument(
      doc: CatalogSyncDocument.empty,
      zipPath: remoteZip.path,
    );
    final zipBytes = await remoteZip.readAsBytes();
    final firstDownloadGate = Completer<void>();
    final transfer = _GatedDownloadTransfer(firstDownloadGate, zipBytes);
    final sync = WebDavSyncService(
      loadConfig: () async => cfg,
      loadLocalDocument: () async => CatalogSyncDocument.empty,
      applyDocument: (_) async {},
      baseStore: CatalogSyncBaseStore(
        pathProvider: () => p.join(temp.path, 'sync_base.json'),
      ),
      zipTransfer: transfer,
      catalogZip: codec,
    );
    addTearDown(sync.dispose);

    final autoFuture = sync.mergeNow(automatic: true);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    final manualFuture = sync.pullNow();
    await Future<void>.delayed(const Duration(milliseconds: 50));
    firstDownloadGate.complete();

    await Future.wait([autoFuture, manualFuture]);
    expect(sync.status, CatalogSyncStatus.success);
    expect(transfer.downloadCount, 2);
  });

  test('AutoConfigBackupService 在同步写入进行中延后采样', () async {
    final auto = AutoConfigBackupService(
      loadServers: () async => const [],
      isWriteBusy: () => true,
    );
    addTearDown(auto.dispose);

    final res = await auto.backupIfChanged();
    expect(res.ok, isTrue);
    expect(res.message, contains('延后'));
  });

  test('P0-01 传输中途删除 MCP 写入的新 tombstone 不会被清空且下次 merge 不复活', () async {
    final temp = await Directory.systemTemp.createTemp('tombstone_inflight_');
    addTearDown(() async => temp.delete(recursive: true));

    const cfg = WebDavConfig(
      enabled: true,
      serverUrl: 'https://dav.example.com/',
      username: 'u',
      password: 'p',
      remotePath: '/AgentHub',
      autoSync: false,
      autoPull: false,
      pollIntervalSeconds: 60,
      pushDebounceSeconds: 5,
    );
    const srv = SyncableServer(
      id: 'srv-a',
      name: 'Srv A',
      transport: 'stdio',
      command: 'node',
      updatedAt: 1000,
    );
    final basePath = p.join(temp.path, 'sync_base.json');
    final baseStore = CatalogSyncBaseStore(pathProvider: () => basePath);
    final codec = CatalogZipCodec();
    final remoteZip = File(p.join(temp.path, 'catalog.zip'));
    await codec.writeDocument(
      doc: const CatalogSyncDocument(servers: [srv], updatedAt: 1000),
      zipPath: remoteZip.path,
    );
    final uploadGate = Completer<void>();
    final uploadStarted = Completer<void>();
    final transfer = _GatedUploadTransfer(
      uploadStarted: uploadStarted,
      uploadGate: uploadGate,
    );
    transfer.files[WebDavZipPaths.catalogZip(cfg)] =
        await remoteZip.readAsBytes();

    var localDoc = const CatalogSyncDocument(servers: [srv], updatedAt: 1000);
    final sync = WebDavSyncService(
      loadConfig: () async => cfg,
      loadLocalDocument: () async => localDoc,
      applyDocument: (doc) async => localDoc = doc,
      baseStore: baseStore,
      zipTransfer: transfer,
      catalogZip: codec,
    );
    addTearDown(sync.dispose);

    final pushFuture = sync.pushNow();
    await uploadStarted.future;
    await sync.rememberTombstoneAndPersist('srv-a');
    localDoc = CatalogSyncDocument.empty;
    uploadGate.complete();
    await pushFuture;

    expect(sync.tombstones.containsKey('srv-a'), isTrue);
    final persistedPending = await baseStore.loadPendingTombstones();
    expect(persistedPending.containsKey('srv-a'), isTrue);

    await sync.mergeNow();
    expect(localDoc.servers, isEmpty);
  });

  test('P0-01 skipEmpty=true 仍推送仅含 tombstone 的删光清单，真正空库仍跳过', () async {
    final temp = await Directory.systemTemp.createTemp('skip_empty_tomb_');
    addTearDown(() async => temp.delete(recursive: true));

    const cfg = WebDavConfig(
      enabled: true,
      serverUrl: 'https://dav.example.com/',
      username: 'u',
      password: 'p',
      remotePath: '/AgentHub',
      autoSync: false,
      autoPull: false,
      pollIntervalSeconds: 60,
      pushDebounceSeconds: 5,
    );
    final transfer = _CountingUploadTransfer();
    final sync = WebDavSyncService(
      loadConfig: () async => cfg,
      loadLocalDocument: () async => CatalogSyncDocument.empty,
      applyDocument: (_) async {},
      baseStore: CatalogSyncBaseStore(
        pathProvider: () => p.join(temp.path, 'sync_base.json'),
      ),
      zipTransfer: transfer,
    );
    addTearDown(sync.dispose);

    await sync.pushNow(skipEmpty: true);
    expect(sync.lastOpSkipped, isTrue);
    expect(transfer.uploadCount, 0);

    await sync.rememberTombstoneAndPersist('deleted-last');
    await sync.pushNow(skipEmpty: true);
    expect(sync.lastOpSkipped, isFalse);
    expect(transfer.uploadCount, 1);
  });

  test('P0-01 慢 loadConfig 下并发 pullNow 严格串行且自动同步遇忙置脏标记补跑', () async {
    final temp = await Directory.systemTemp.createTemp('slow_cfg_lock_');
    addTearDown(() async => temp.delete(recursive: true));

    const cfg = WebDavConfig(
      enabled: true,
      serverUrl: 'https://dav.example.com/',
      username: 'u',
      password: 'p',
      remotePath: '/AgentHub',
      autoSync: false,
      autoPull: false,
      pollIntervalSeconds: 60,
      pushDebounceSeconds: 5,
    );
    final codec = CatalogZipCodec();
    final remoteZip = File(p.join(temp.path, 'catalog.zip'));
    await codec.writeDocument(
      doc: CatalogSyncDocument.empty,
      zipPath: remoteZip.path,
    );
    final transfer = _ConcurrencyCheckingTransfer(
      await remoteZip.readAsBytes(),
    );
    final sync = WebDavSyncService(
      loadConfig: () async {
        await Future<void>.delayed(const Duration(milliseconds: 40));
        return cfg;
      },
      loadLocalDocument: () async => CatalogSyncDocument.empty,
      applyDocument: (_) async {},
      baseStore: CatalogSyncBaseStore(
        pathProvider: () => p.join(temp.path, 'sync_base.json'),
      ),
      zipTransfer: transfer,
      catalogZip: codec,
    );
    addTearDown(sync.dispose);

    final f1 = sync.pullNow(force: true);
    final f2 = sync.pullNow(force: true);
    final autoWhileBusy = sync.mergeNow(automatic: true);
    await Future.wait([f1, f2, autoWhileBusy]);
    await Future<void>.delayed(const Duration(milliseconds: 120));

    expect(transfer.maxConcurrent, 1);
    expect(transfer.totalDownloads, greaterThanOrEqualTo(3));
  });

  test('P0-01 dispose 在 loadConfig 完成前触发不创建悬挂 Timer', () async {
    final cfgGate = Completer<WebDavConfig>();
    const cfg = WebDavConfig(
      enabled: true,
      serverUrl: 'https://dav.example.com/',
      username: 'u',
      password: 'p',
      remotePath: '/AgentHub',
      autoSync: true,
      autoPull: true,
      pollIntervalSeconds: 1,
      pushDebounceSeconds: 0,
    );
    final transfer = _CountingUploadTransfer();
    final sync = WebDavSyncService(
      loadConfig: () => cfgGate.future,
      loadLocalDocument: () async => CatalogSyncDocument.empty,
      applyDocument: (_) async {},
      zipTransfer: transfer,
    );

    sync.schedulePush();
    final pollFuture = sync.startPolling();
    sync.dispose();
    cfgGate.complete(cfg);
    await pollFuture;
    await Future<void>.delayed(const Duration(milliseconds: 80));

    expect(transfer.uploadCount, 0);
  });

  test('P0-04 SkillFolderCopy 支持目录覆盖同名文件并拦截目标 Symlink/Junction', () async {
    final temp = await Directory.systemTemp.createTemp('folder_copy_guard_');
    addTearDown(() async => temp.delete(recursive: true));

    final src = Directory(p.join(temp.path, 'src'))..createSync();
    final dst = Directory(p.join(temp.path, 'dst'))..createSync();
    final outside = Directory(p.join(temp.path, 'outside'))..createSync();

    // Source has directory `item/file.txt`, target has plain file `item`
    File(p.join(src.path, 'item', 'file.txt'))
      ..createSync(recursive: true)
      ..writeAsStringSync('from-dir');
    File(p.join(dst.path, 'item')).writeAsStringSync('old-file');

    final copyRes = await const SkillFolderCopy().copyContents(
      sourceDir: src.path,
      targetDir: dst.path,
    );
    expect(copyRes.copiedFiles, 1);
    expect(
      File(p.join(dst.path, 'item', 'file.txt')).readAsStringSync(),
      'from-dir',
    );

    // Create directory junction/symlink inside target pointing outside
    final linkPath = p.join(dst.path, 'escape');
    await _createDirLink(linkPath, outside.path);
    File(p.join(src.path, 'escape', 'pwn.txt'))
      ..createSync(recursive: true)
      ..writeAsStringSync('evil');

    await expectLater(
      const SkillFolderCopy().copyContents(
        sourceDir: src.path,
        targetDir: dst.path,
      ),
      throwsFormatException,
    );
    expect(File(p.join(outside.path, 'pwn.txt')).existsSync(), isFalse);
  });

  test('P0-04 ZipDirectoryCodec 拦截目标 Junction 与流式超限 Zip Bomb', () async {
    final temp = await Directory.systemTemp.createTemp('zip_safety_guard_');
    addTearDown(() async => temp.delete(recursive: true));

    final src = Directory(p.join(temp.path, 'src'))..createSync();
    File(p.join(src.path, 'escape', 'pwn.txt'))
      ..createSync(recursive: true)
      ..writeAsStringSync('evil');
    final packed = await const ZipDirectoryCodec().packDirectoryToBytes(
      sourceDir: src.path,
    );

    final target = Directory(p.join(temp.path, 'target'))..createSync();
    final outside = Directory(p.join(temp.path, 'outside'))..createSync();
    await _createDirLink(p.join(target.path, 'escape'), outside.path);

    await expectLater(
      const ZipDirectoryCodec().extractBytes(
        zipBytes: packed.bytes,
        targetDir: target.path,
        wipeTarget: false,
      ),
      throwsFormatException,
    );
    expect(File(p.join(outside.path, 'pwn.txt')).existsSync(), isFalse);

    // Zip Bomb: 256 KB zeros compressed tiny, extracted with 32 KB limit
    final bombSrc = Directory(p.join(temp.path, 'bomb_src'))..createSync();
    File(p.join(bombSrc.path, 'zeros.bin')).writeAsBytesSync(
      Uint8List(256 * 1024),
    );
    final bombZip = await const ZipDirectoryCodec().packDirectoryToBytes(
      sourceDir: bombSrc.path,
    );
    expect(bombZip.bytes.length, lessThan(32 * 1024));

    final bombTarget = Directory(p.join(temp.path, 'bomb_out'))..createSync();
    await expectLater(
      const ZipDirectoryCodec().extractBytes(
        zipBytes: bombZip.bytes,
        targetDir: bombTarget.path,
        wipeTarget: false,
        maxTotalBytes: 32 * 1024,
      ),
      throwsFormatException,
    );
    expect(File(p.join(bombTarget.path, 'zeros.bin')).existsSync(), isFalse);
  });

  test('P0-04 decodeZipSafe 拦截或跳过 UNIX symlink 条目且不解压其载荷', () async {
    final temp = await Directory.systemTemp.createTemp('zip_unix_symlink_');
    addTearDown(() async => temp.delete(recursive: true));

    final archive = Archive()
      ..addFile(ArchiveFile.bytes('safe.txt', 'ok'.codeUnits))
      ..addFile(ArchiveFile.bytes('evil_link', Uint8List(512 * 1024)));
    final raw = Uint8List.fromList(ZipEncoder().encodeBytes(archive));
    // Patch the central directory header for `evil_link` to UNIX symlink (versionMadeBy >> 8 == 3, mode == 0xa1ff).
    final bd = ByteData.sublistView(raw);
    for (var i = 0; i <= raw.length - 46; i++) {
      if (bd.getUint32(i, Endian.little) != 0x02014b50) continue;
      final nameLen = bd.getUint16(i + 28, Endian.little);
      final name = String.fromCharCodes(raw.sublist(i + 46, i + 46 + nameLen));
      if (name == 'evil_link') {
        bd.setUint16(i + 4, (3 << 8) | 0x1e, Endian.little);
        bd.setUint32(i + 38, 0xa1ff << 16, Endian.little);
      }
    }

    final out = Directory(p.join(temp.path, 'out'))..createSync();
    final extracted = await const ZipDirectoryCodec().extractBytes(
      zipBytes: raw,
      targetDir: out.path,
      wipeTarget: false,
      maxTotalBytes: 1024,
    );
    expect(extracted, 1);
    expect(File(p.join(out.path, 'safe.txt')).readAsStringSync(), 'ok');
    expect(File(p.join(out.path, 'evil_link')).existsSync(), isFalse);

    final resources = ClientResources(
      {'cursor/commands': out.path},
      temp,
    );
    expect(() => resources.unpack(raw), throwsFormatException);
  });

  test('syncNow 在单次锁内完成合并与上传且不会被并发 pushNow 插入撕裂', () async {
    final temp = await Directory.systemTemp.createTemp('syncnow_single_lock_');
    addTearDown(() async => temp.delete(recursive: true));

    const cfg = WebDavConfig(
      enabled: true,
      serverUrl: 'https://dav.example.com/',
      username: 'u',
      password: 'p',
      remotePath: '/AgentHub',
      autoSync: false,
      autoPull: false,
      pollIntervalSeconds: 60,
      pushDebounceSeconds: 5,
    );

    final codec = CatalogZipCodec();
    final remoteZip = File(p.join(temp.path, 'remote.zip'));
    await codec.writeDocument(
      doc: const CatalogSyncDocument(
        servers: [
          SyncableServer(
            id: 'srv-remote',
            name: 'Remote',
            transport: 'stdio',
            command: 'npx',
            updatedAt: 1000,
          ),
        ],
        updatedAt: 1000,
      ),
      zipPath: remoteZip.path,
    );

    final downloadStarted = Completer<void>();
    final releaseDownload = Completer<void>();
    final events = <String>[];
    final transfer = _SingleLockTraceTransfer(
      initialFiles: {
        WebDavZipPaths.catalogZip(cfg): await remoteZip.readAsBytes(),
      },
      downloadStarted: downloadStarted,
      releaseDownload: releaseDownload,
      events: events,
    );

    var localDoc = const CatalogSyncDocument(
      servers: [
        SyncableServer(
          id: 'srv-local',
          name: 'Local',
          transport: 'stdio',
          command: 'node',
          updatedAt: 2000,
        ),
      ],
      updatedAt: 2000,
    );

    final sync = WebDavSyncService(
      loadConfig: () async => cfg,
      loadLocalDocument: () async => localDoc,
      applyDocument: (doc) async => localDoc = doc,
      baseStore: CatalogSyncBaseStore(
        pathProvider: () => p.join(temp.path, 'base.json'),
      ),
      zipTransfer: transfer,
      catalogZip: codec,
    );
    addTearDown(sync.dispose);

    final syncFuture = sync.syncNow();
    await downloadStarted.future;
    final concurrentPush = sync.pushNow();
    await Future<void>.delayed(const Duration(milliseconds: 20));
    // pushNow must NOT upload before syncNow finishes both download-merge and upload.
    expect(events, ['download:start']);

    releaseDownload.complete();
    await Future.wait([syncFuture, concurrentPush]);

    expect(events.first, 'download:start');
    expect(events[1], 'download:end');
    expect(events[2], 'upload');
    expect(
      localDoc.servers.map((s) => s.id).toSet(),
      containsAll(['srv-local', 'srv-remote']),
    );
  });
}

Future<void> _createDirLink(String linkPath, String targetPath) async {
  if (Platform.isWindows) {
    final res = await Process.run('cmd', [
      '/c',
      'mklink',
      '/J',
      linkPath,
      targetPath,
    ]);
    if (res.exitCode != 0) {
      throw StateError('mklink /J failed: ${res.stderr}');
    }
    return;
  }
  await Link(linkPath).create(targetPath);
}

class _GatedDownloadTransfer extends _InMemoryCatalogTransfer {
  _GatedDownloadTransfer(this.firstGate, this.payload);

  final Completer<void> firstGate;
  final Uint8List payload;
  int downloadCount = 0;

  @override
  Future<Uint8List?> downloadBytes({
    required Client client,
    required String remotePath,
  }) async {
    downloadCount += 1;
    if (downloadCount == 1) {
      await firstGate.future;
    }
    return Uint8List.fromList(payload);
  }
}

class _FailingDownloadTransfer extends _InMemoryCatalogTransfer {
  int uploadCount = 0;

  @override
  Future<Uint8List?> downloadBytes({
    required Client client,
    required String remotePath,
  }) async {
    throw StateError('503 Service Unavailable');
  }

  @override
  Future<void> uploadBytes({
    required Client client,
    required Uint8List bytes,
    required String remotePath,
  }) async {
    uploadCount += 1;
  }
}

class _CountingUploadTransfer extends _InMemoryCatalogTransfer {
  int uploadCount = 0;

  @override
  Future<void> uploadBytes({
    required Client client,
    required Uint8List bytes,
    required String remotePath,
  }) async {
    uploadCount += 1;
    await super.uploadBytes(client: client, bytes: bytes, remotePath: remotePath);
  }
}

class _GatedUploadTransfer extends _InMemoryCatalogTransfer {
  _GatedUploadTransfer({
    required this.uploadStarted,
    required this.uploadGate,
  });

  final Completer<void> uploadStarted;
  final Completer<void> uploadGate;

  @override
  Future<void> uploadBytes({
    required Client client,
    required Uint8List bytes,
    required String remotePath,
  }) async {
    if (!uploadStarted.isCompleted) uploadStarted.complete();
    await uploadGate.future;
    await super.uploadBytes(client: client, bytes: bytes, remotePath: remotePath);
  }
}

class _ConcurrencyCheckingTransfer extends _InMemoryCatalogTransfer {
  _ConcurrencyCheckingTransfer(this.payload);

  final Uint8List payload;
  int currentConcurrent = 0;
  int maxConcurrent = 0;
  int totalDownloads = 0;

  @override
  Future<Uint8List?> downloadBytes({
    required Client client,
    required String remotePath,
  }) async {
    totalDownloads += 1;
    currentConcurrent += 1;
    if (currentConcurrent > maxConcurrent) {
      maxConcurrent = currentConcurrent;
    }
    try {
      await Future<void>.delayed(const Duration(milliseconds: 50));
      return Uint8List.fromList(payload);
    } finally {
      currentConcurrent -= 1;
    }
  }
}

class _SingleLockTraceTransfer extends _InMemoryCatalogTransfer {
  _SingleLockTraceTransfer({
    required Map<String, Uint8List> initialFiles,
    required this.downloadStarted,
    required this.releaseDownload,
    required this.events,
  }) {
    files.addAll(initialFiles);
  }

  final Completer<void> downloadStarted;
  final Completer<void> releaseDownload;
  final List<String> events;
  bool _gatedFirst = false;

  @override
  Future<Uint8List?> downloadBytes({
    required Client client,
    required String remotePath,
  }) async {
    if (!_gatedFirst) {
      _gatedFirst = true;
      events.add('download:start');
      if (!downloadStarted.isCompleted) downloadStarted.complete();
      await releaseDownload.future;
      events.add('download:end');
    }
    return super.downloadBytes(client: client, remotePath: remotePath);
  }

  @override
  Future<void> uploadBytes({
    required Client client,
    required Uint8List bytes,
    required String remotePath,
  }) async {
    events.add('upload');
    await super.uploadBytes(client: client, bytes: bytes, remotePath: remotePath);
  }
}

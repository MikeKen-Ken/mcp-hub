import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:mcp_hub/features/skill_sync/agent_resource_kind.dart';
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

class _InMemoryCatalogTransfer extends WebDavZipTransfer {
  final Map<String, Uint8List> files = {};

  @override
  Client? clientFor(WebDavConfig config) =>
      config.isConfigured ? newClient(config.serverUrl) : null;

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
}

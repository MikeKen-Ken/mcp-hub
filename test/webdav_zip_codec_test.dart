import 'dart:io';

import 'package:archive/archive.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:mcp_hub/webdav/catalog_sync_document.dart';
import 'package:mcp_hub/webdav/catalog_zip_codec.dart';
import 'package:mcp_hub/webdav/webdav_config.dart';
import 'package:mcp_hub/webdav/webdav_zip_paths.dart';
import 'package:mcp_hub/webdav/zip_directory_codec.dart';
import 'package:mcp_hub/webdav/zip_package_meta.dart';
import 'package:path/path.dart' as p;

void main() {
  late Directory temp;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('mcp_hub_zip_codec_');
  });

  tearDown(() async {
    if (await temp.exists()) await temp.delete(recursive: true);
  });

  test('远端压缩包使用固定名', () {
    const config = WebDavConfig(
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
    expect(WebDavZipPaths.catalogZip(config), '/AgentHub/catalog.zip');
    expect(WebDavZipPaths.resourceZip(config, 'skills'), '/AgentHub/skills.zip');
    expect(
      WebDavZipPaths.resourceZip(config, 'commands'),
      '/AgentHub/commands.zip',
    );
    expect(WebDavZipPaths.resourceZip(config, 'rules'), '/AgentHub/rules.zip');
    expect(WebDavZipPaths.resourceZip(config, 'hooks'), '/AgentHub/hooks.zip');
  });

  test('目录打包再解压可还原文件，并跳过点开头条目', () async {
    final source = Directory(p.join(temp.path, 'src'));
    await File(p.join(source.path, 'a.txt')).create(recursive: true);
    await File(p.join(source.path, 'a.txt')).writeAsString('hello');
    await File(p.join(source.path, 'nested', 'b.txt')).create(recursive: true);
    await File(p.join(source.path, 'nested', 'b.txt')).writeAsString('world');
    await File(p.join(source.path, '.secret')).create(recursive: true);
    await File(p.join(source.path, '.secret')).writeAsString('no');

    final zipPath = p.join(temp.path, 'pack.zip');
    const codec = ZipDirectoryCodec();
    await codec.packDirectory(sourceDir: source.path, zipPath: zipPath);

    final dest = Directory(p.join(temp.path, 'dest'));
    final count = await codec.extractTo(
      zipPath: zipPath,
      targetDir: dest.path,
      wipeTarget: true,
    );
    expect(count, 2);
    expect(await File(p.join(dest.path, 'a.txt')).readAsString(), 'hello');
    expect(
      await File(p.join(dest.path, 'nested', 'b.txt')).readAsString(),
      'world',
    );
    expect(File(p.join(dest.path, '.secret')).existsSync(), isFalse);

    final destFromBytes = Directory(p.join(temp.path, 'dest_bytes'));
    final fromBytes = await codec.extractBytes(
      zipBytes: await File(zipPath).readAsBytes(),
      targetDir: destFromBytes.path,
      wipeTarget: true,
    );
    expect(fromBytes, 2);
    expect(
      await File(p.join(destFromBytes.path, 'a.txt')).readAsString(),
      'hello',
    );
  });

  test('catalog.zip 可往返清单文档', () async {
    const doc = CatalogSyncDocument(
      servers: [
        SyncableServer(
          id: 'demo',
          name: 'Demo',
          transport: 'stdio',
          updatedAt: 42,
          command: 'npx',
        ),
      ],
      updatedAt: 42,
      tombstones: {'gone': 1},
    );
    final zipPath = p.join(temp.path, 'catalog.zip');
    final codec = CatalogZipCodec();
    await codec.writeDocument(doc: doc, zipPath: zipPath);
    final restored = await codec.readDocument(zipPath);
    expect(restored.updatedAt, 42);
    expect(restored.servers.single.id, 'demo');
    expect(restored.tombstones['gone'], 1);
  });

  test('资源压缩包写入上传时间，解压时不落入目标目录', () async {
    final source = Directory(p.join(temp.path, 'skills'));
    await File(p.join(source.path, 'demo.txt')).create(recursive: true);
    await File(p.join(source.path, 'demo.txt')).writeAsString('ok');

    final zipPath = p.join(temp.path, 'skills.zip');
    const codec = ZipDirectoryCodec();
    final uploadedAt = DateTime.utc(2026, 8, 17, 1, 30);
    final meta = ZipPackageMeta(uploadedAt: uploadedAt);
    await codec.packDirectory(
      sourceDir: source.path,
      zipPath: zipPath,
      extraEntries: {ZipPackageMeta.entryName: meta.toUtf8Json()},
    );

    final restoredMeta = await codec.readPackageMeta(zipPath);
    expect(restoredMeta?.uploadedAt.toUtc(), uploadedAt);

    final dest = Directory(p.join(temp.path, 'skills_out'));
    final count = await codec.extractTo(
      zipPath: zipPath,
      targetDir: dest.path,
      wipeTarget: true,
    );
    expect(count, 1);
    expect(File(p.join(dest.path, 'demo.txt')).existsSync(), isTrue);
    expect(
      File(p.join(dest.path, ZipPackageMeta.entryName)).existsSync(),
      isFalse,
    );
  });

  test('ZipDirectoryCodec 拒绝绝对路径、盘符、目录穿越和 symlink 条目并放行合法双点文件名', () async {
    final archive = Archive()
      ..addFile(ArchiveFile('/evil_abs.txt', 4, 'evil'.codeUnits))
      ..addFile(ArchiveFile('C:/evil_drive.txt', 4, 'evil'.codeUnits))
      ..addFile(ArchiveFile('../evil_up.txt', 4, 'evil'.codeUnits))
      ..addFile(ArchiveFile('sub/../../evil_nested.txt', 4, 'evil'.codeUnits))
      ..addFile(ArchiveFile('notes..md', 2, 'ok'.codeUnits))
      ..addFile(ArchiveFile('safe/a.txt', 1, 'a'.codeUnits));
    final symlink = ArchiveFile('link.txt', 4, '/etc'.codeUnits)
      ..mode = 0xa1ff
      ..symbolicLink = '/etc';
    archive.addFile(symlink);

    final zipBytes = ZipEncoder().encodeBytes(archive);
    final dest = Directory(p.join(temp.path, 'zip_safe_out'));
    final count = await const ZipDirectoryCodec().extractBytes(
      zipBytes: zipBytes,
      targetDir: dest.path,
      wipeTarget: true,
    );

    expect(count, 2);
    expect(File(p.join(dest.path, 'notes..md')).readAsStringSync(), 'ok');
    expect(File(p.join(dest.path, 'safe', 'a.txt')).readAsStringSync(), 'a');
    expect(File(p.join(dest.path, 'link.txt')).existsSync(), isFalse);
    expect(File(p.join(dest.path, 'evil_abs.txt')).existsSync(), isFalse);
    expect(File(p.join(dest.path, 'evil_drive.txt')).existsSync(), isFalse);
    expect(File(p.join(temp.path, 'evil_up.txt')).existsSync(), isFalse);
  });

  test('P1-04 extractBytesWithMeta dirHash matches computeEntriesHash with .syncignore', () async {
    final source = Directory(p.join(temp.path, 'hash_src'))..createSync();
    File(p.join(source.path, '.syncignore')).writeAsStringSync('ignored.txt\n');
    File(p.join(source.path, 'keep.txt')).writeAsStringSync('hello');
    File(p.join(source.path, 'ignored.txt')).writeAsStringSync('skip-me');
    File(p.join(source.path, 'sub', 'a.md'))
      ..createSync(recursive: true)
      ..writeAsStringSync('# sub');

    const codec = ZipDirectoryCodec();
    final packed = await codec.packDirectoryToBytes(
      sourceDir: source.path,
      skipDotEntries: true,
      useSyncPackFilter: false,
    );
    final dest = Directory(p.join(temp.path, 'hash_out'));
    final extracted = await codec.extractBytesWithMeta(
      zipBytes: packed.bytes,
      targetDir: dest.path,
      wipeTarget: true,
      skipDotEntries: true,
      computeDirHash: true,
      useSyncPackFilterForHash: true,
    );
    final entries = await codec.collectDirectoryEntries(
      sourceDir: dest.path,
      skipDotEntries: true,
      useSyncPackFilter: true,
    );
    final expectedHash = await codec.computeEntriesHash(entries);
    expect(extracted.dirHash, expectedHash);
  });

  test('P1-04 extractBytesWithMeta dirHash matches computeEntriesHash for plugin pack with skipDotEntries=false', () async {
    final source = Directory(p.join(temp.path, 'plugin_hash_src'))..createSync();
    File(p.join(source.path, '.syncignore')).writeAsStringSync('local.tmp\n');
    File(p.join(source.path, 'plugin.json')).writeAsStringSync('{"name":"demo"}');
    File(p.join(source.path, 'local.tmp')).writeAsStringSync('skip');
    File(p.join(source.path, '.data', 'state.json'))
      ..createSync(recursive: true)
      ..writeAsStringSync('{"state":1}');

    const codec = ZipDirectoryCodec();
    final packed = await codec.packDirectoryToBytes(
      sourceDir: source.path,
      skipDotEntries: false,
      useSyncPackFilter: false,
    );
    final dest = Directory(p.join(temp.path, 'plugin_hash_out'));
    final extracted = await codec.extractBytesWithMeta(
      zipBytes: packed.bytes,
      targetDir: dest.path,
      wipeTarget: true,
      skipDotEntries: false,
      computeDirHash: true,
      useSyncPackFilterForHash: true,
    );
    final entries = await codec.collectDirectoryEntries(
      sourceDir: dest.path,
      skipDotEntries: false,
      useSyncPackFilter: true,
    );
    expect(extracted.dirHash, await codec.computeEntriesHash(entries));
  });

  test(
    'extractBytes wipeTarget: true falls back to in-place mirror when target directory is CWD-locked',
    () async {
      final targetDir = Directory(p.join(temp.path, 'cwd_locked_target'));
      await File(p.join(targetDir.path, 'same.txt')).create(recursive: true);
      await File(p.join(targetDir.path, 'same.txt')).writeAsString('keep');
      await File(p.join(targetDir.path, 'mod.txt')).writeAsString('old');
      await File(p.join(targetDir.path, 'stale.txt')).writeAsString('gone');
      await File(p.join(targetDir.path, 'stale_dir', 'nested.txt'))
          .create(recursive: true);
      await File(p.join(targetDir.path, 'stale_dir', 'nested.txt'))
          .writeAsString('gone-nested');

      final srcDir = Directory(p.join(temp.path, 'cwd_locked_src'));
      await File(p.join(srcDir.path, 'same.txt')).create(recursive: true);
      await File(p.join(srcDir.path, 'same.txt')).writeAsString('keep');
      await File(p.join(srcDir.path, 'mod.txt')).writeAsString('new');
      await File(p.join(srcDir.path, 'sub', 'added.txt'))
          .create(recursive: true);
      await File(p.join(srcDir.path, 'sub', 'added.txt')).writeAsString('plus');

      const codec = ZipDirectoryCodec();
      final packed = await codec.packDirectoryToBytes(
        sourceDir: srcDir.path,
        skipDotEntries: true,
        useSyncPackFilter: false,
      );

      final systemRoot = Platform.environment['SystemRoot'];
      final exe = (systemRoot != null && systemRoot.isNotEmpty)
          ? p.join(systemRoot, 'System32', 'findstr.exe')
          : 'findstr.exe';
      final locker = await Process.start(
        exe,
        const ['^'],
        workingDirectory: targetDir.path,
      );
      try {
        final count = await codec.extractBytes(
          zipBytes: packed.bytes,
          targetDir: targetDir.path,
          wipeTarget: true,
        );
        expect(count, 3);
        expect(
          await File(p.join(targetDir.path, 'same.txt')).readAsString(),
          'keep',
        );
        expect(
          await File(p.join(targetDir.path, 'mod.txt')).readAsString(),
          'new',
        );
        expect(
          await File(p.join(targetDir.path, 'sub', 'added.txt')).readAsString(),
          'plus',
        );
        expect(
          await File(p.join(targetDir.path, 'stale.txt')).exists(),
          isFalse,
        );
        expect(
          await Directory(p.join(targetDir.path, 'stale_dir')).exists(),
          isFalse,
        );
        final leftovers = targetDir.parent
            .listSync(followLinks: false)
            .map((e) => p.basename(e.path))
            .where(
              (name) =>
                  name.startsWith('.mcp_hub_extract_') ||
                  name.startsWith('.mcp_hub_bak_'),
            )
            .toList();
        expect(leftovers, isEmpty);
      } finally {
        locker.kill();
        await locker.exitCode;
      }
    },
    skip: !Platform.isWindows,
  );
}
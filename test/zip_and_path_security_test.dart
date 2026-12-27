import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mcp_hub/features/app_update/app_update_installer.dart';
import 'package:mcp_hub/features/codex_tweaks/codex_tweaks_sync.dart';
import 'package:mcp_hub/features/skill_sync/skill_webdav_folder_sync.dart';
import 'package:mcp_hub/services/mcp_paths_io.dart';
import 'package:mcp_hub/services/mcp_repo_service.dart';
import 'package:mcp_hub/services/repo_name.dart';
import 'package:mcp_hub/webdav/catalog_sync_document.dart';
import 'package:mcp_hub/webdav/catalog_sync_mapper.dart';
import 'package:mcp_hub/webdav/catalog_zip_codec.dart';
import 'package:mcp_hub/webdav/package_sync_state_store.dart';
import 'package:mcp_hub/webdav/webdav_config.dart';
import 'package:mcp_hub/webdav/webdav_zip_paths.dart';
import 'package:mcp_hub/webdav/webdav_zip_transfer.dart';
import 'package:mcp_hub/webdav/zip_package_meta.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:webdav_client/webdav_client.dart' as webdav;

Uint8List _patchCentralDirVersionMadeByUnix(Uint8List zipBytes) {
  final out = Uint8List.fromList(zipBytes);
  final bd = ByteData.sublistView(out);
  for (var i = 0; i + 46 <= out.length; i++) {
    if (bd.getUint32(i, Endian.little) == 0x02014b50) {
      // versionMadeBy: OS=3 (Unix), version=20 -> 0x0314
      bd.setUint16(i + 4, 0x0314, Endian.little);
    }
  }
  return out;
}

Uint8List _forgeDeclaredUncompressedSize(Uint8List zipBytes, int forgedSize) {
  final out = Uint8List.fromList(zipBytes);
  final bd = ByteData.sublistView(out);
  for (var i = 0; i + 30 <= out.length; i++) {
    if (bd.getUint32(i, Endian.little) == 0x04034b50) {
      bd.setUint32(i + 22, forgedSize, Endian.little);
    } else if (i + 46 <= out.length &&
        bd.getUint32(i, Endian.little) == 0x02014b50) {
      bd.setUint32(i + 24, forgedSize, Endian.little);
    }
  }
  return out;
}

Uint8List _encodeWithDeflate(Archive archive) =>
    ZipEncoder().encodeBytes(archive, level: DeflateLevel.bestSpeed);

Archive _buildValidCodexArchive() {
  final manifest = jsonEncode({
    'name': 'ct-ken',
    'version': '0.15.3',
    'codexTweaks': {
      'apiVersion': 3,
      'entrypoints': {'renderer': 'src/index.js', 'node': 'src/node.js'},
    },
  });
  return Archive()
    ..addFile(ArchiveFile.bytes('package.json', utf8.encode(manifest)))
    ..addFile(ArchiveFile.bytes('src/index.js', utf8.encode('console.log(1)')))
    ..addFile(ArchiveFile.bytes('src/node.js', utf8.encode('module.exports={}')))
    ..addFile(ArchiveFile.bytes('src/style.css', utf8.encode('body{}')));
}

class _FakeLegacyWebDavClient extends Fake implements webdav.Client {
  _FakeLegacyWebDavClient({
    required this.dirs,
    required this.fileBodies,
    this.failOnReadFileRemote,
  });

  final Map<String, List<webdav.File>> dirs;
  final Map<String, Uint8List> fileBodies;
  final String? failOnReadFileRemote;

  @override
  Future<List<webdav.File>> readDir(
    String path, [
    Object? cancelToken,
  ]) async {
    final items = dirs[path];
    if (items == null) {
      throw const HttpException('404 Not Found');
    }
    return items;
  }

  @override
  Future<void> read2File(
    String path,
    String savePath, {
    void Function(int count, int total)? onProgress,
    Object? cancelToken,
  }) async {
    if (failOnReadFileRemote != null && path == failOnReadFileRemote) {
      throw const HttpException('500 Internal Server Error');
    }
    final bytes = fileBodies[path];
    if (bytes == null) {
      throw HttpException('404 Not Found: $path');
    }
    await File(savePath).writeAsBytes(bytes, flush: true);
  }
}

class _LegacyOnlyTransfer extends WebDavZipTransfer {
  _LegacyOnlyTransfer(this.client);

  final webdav.Client client;

  @override
  webdav.Client? clientFor(WebDavConfig config) => client;

  @override
  Future<RemoteFileStat?> readRemoteStat({
    required webdav.Client client,
    required String remotePath,
    bool forceRefresh = false,
  }) async => null;

  @override
  Future<DateTime?> readRemoteModifiedAt({
    required webdav.Client client,
    required String remotePath,
  }) async => null;

  @override
  Future<Uint8List?> downloadBytes({
    required webdav.Client client,
    required String remotePath,
  }) async => null;
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('ZIP decoder hardening (4 decoders)', () {
    test('CatalogZipCodec rejects entry-count bomb, size bomb, forged deflate bomb, symlinks, and traversal', () async {
      final codec = CatalogZipCodec();
      final validDoc = const CatalogSyncDocument(
        servers: [
          SyncableServer(
            id: 'demo',
            name: 'Demo',
            transport: 'stdio',
            updatedAt: 1,
            command: 'npx',
          ),
        ],
        updatedAt: 1,
      );
      final validBytes = await codec.encodeDocumentBytes(validDoc);
      expect(codec.decodeBytes(validBytes).servers.single.id, 'demo');

      // 1. Entry count > 64
      final manyArchive = Archive();
      for (var i = 0; i < 65; i++) {
        manyArchive.addFile(ArchiveFile.bytes('extra_$i.txt', [1]));
      }
      manyArchive.addFile(
        ArchiveFile.bytes(WebDavZipPaths.catalogEntryName, utf8.encode('{}')),
      );
      expect(
        () => codec.decodeBytes(_encodeWithDeflate(manyArchive)),
        throwsFormatException,
      );

      // 2. Declared size > 8MB bomb
      final bombBytes = Uint8List(9 * 1024 * 1024);
      final bigCatalog = Archive()
        ..addFile(ArchiveFile.bytes(WebDavZipPaths.catalogEntryName, bombBytes));
      final compressedBig = _encodeWithDeflate(bigCatalog);
      expect(() => codec.decodeBytes(compressedBig), throwsFormatException);

      // 3. Forged header size > 8MB deflate bomb (caught by readZipEntryBounded)
      final forgedBomb = _forgeDeclaredUncompressedSize(compressedBig, 16);
      expect(() => codec.decodeBytes(forgedBomb), throwsFormatException);

      // 4. Symlink entry (mode 0xa1ff & Unix versionMadeBy)
      final symlinkArchive = Archive()
        ..addFile(
          ArchiveFile.bytes(WebDavZipPaths.catalogEntryName, utf8.encode('{}')),
        );
      final linkEntry = ArchiveFile('link', 4, '/etc'.codeUnits)
        ..mode = 0xa1ff
        ..symbolicLink = '/etc';
      symlinkArchive.addFile(linkEntry);
      final linkZip = _encodeWithDeflate(symlinkArchive);
      expect(() => codec.decodeBytes(linkZip), throwsFormatException);
      expect(
        () => codec.decodeBytes(_patchCentralDirVersionMadeByUnix(linkZip)),
        throwsFormatException,
      );

      // 5. Path traversal entry
      for (final badPath in [
        '../catalog.json',
        'sub/../../catalog.json',
        '/catalog.json',
        'C:/catalog.json',
        r'..\catalog.json',
      ]) {
        final travArchive = Archive()
          ..addFile(ArchiveFile.bytes(badPath, utf8.encode('{}')));
        expect(
          () => codec.decodeBytes(_encodeWithDeflate(travArchive)),
          throwsFormatException,
        );
      }
    });

    test('CodexPackage.unpack rejects bombs, forged deflate bomb, symlinks, and traversal', () {
      final validArchive = _buildValidCodexArchive();
      final validBytes = _encodeWithDeflate(validArchive);
      expect(CodexPackage.unpack(validBytes).id, 'ct-ken');

      // 1. Entry count > 100
      final tooMany = _buildValidCodexArchive();
      for (var i = 0; i < 100; i++) {
        tooMany.addFile(ArchiveFile.bytes('src/f$i.js', [1]));
      }
      expect(
        () => CodexPackage.unpack(_encodeWithDeflate(tooMany)),
        throwsFormatException,
      );

      // 2. Uncompressed size > CodexPackage.maxBytes (4MB) + forged header bomb
      final bombArchive = _buildValidCodexArchive()
        ..addFile(
          ArchiveFile.bytes(
            'src/big.js',
            Uint8List(CodexPackage.maxBytes + 64 * 1024),
          ),
        );
      final bombZip = _encodeWithDeflate(bombArchive);
      expect(bombZip.length, lessThan(CodexPackage.maxBytes));
      expect(() => CodexPackage.unpack(bombZip), throwsFormatException);
      final forgedBomb = _forgeDeclaredUncompressedSize(bombZip, 16);
      expect(() => CodexPackage.unpack(forgedBomb), throwsFormatException);

      // 3. Symlinks (mode 0xa1ff & Unix versionMadeBy)
      final symArchive = _buildValidCodexArchive();
      final sym = ArchiveFile('src/link.js', 4, '/etc'.codeUnits)
        ..mode = 0xa1ff
        ..symbolicLink = '/etc';
      symArchive.addFile(sym);
      final symZip = _encodeWithDeflate(symArchive);
      expect(() => CodexPackage.unpack(symZip), throwsFormatException);
      expect(
        () => CodexPackage.unpack(_patchCentralDirVersionMadeByUnix(symZip)),
        throwsFormatException,
      );

      // 4. Traversal paths
      for (final badPath in [
        '../x.js',
        'src/../../x.js',
        '/src/x.js',
        'C:/src/x.js',
        r'src\..\x.js',
      ]) {
        final trav = _buildValidCodexArchive()
          ..addFile(ArchiveFile.bytes(badPath, [1]));
        expect(
          () => CodexPackage.unpack(_encodeWithDeflate(trav)),
          throwsFormatException,
        );
      }
    });

    test('ZipPackageMeta.fromArchiveBytes enforces 64KB entry bound, total-size bound, and ignores unsafe entries', () {
      final okMeta = ZipPackageMeta(uploadedAt: DateTime.utc(2026, 12, 27));
      final okArchive = Archive()
        ..addFile(
          ArchiveFile.bytes(ZipPackageMeta.entryName, okMeta.toUtf8Json()),
        );
      final parsed = ZipPackageMeta.fromArchiveBytes(_encodeWithDeflate(okArchive));
      expect(parsed?.uploadedAt, DateTime.utc(2026, 12, 27));

      // 1. Oversized package.json (> 64KB) rejected by readZipEntryBounded
      final bigJson = utf8.encode(
        jsonEncode({
          'uploadedAt': '2026-12-27T00:00:00Z',
          'pad': 'a' * (70 * 1024),
        }),
      );
      final bigMetaArchive = Archive()
        ..addFile(ArchiveFile.bytes(ZipPackageMeta.entryName, bigJson));
      final bigMetaZip = _encodeWithDeflate(bigMetaArchive);
      expect(
        () => ZipPackageMeta.fromArchiveBytes(bigMetaZip),
        throwsFormatException,
      );
      expect(
        () => ZipPackageMeta.fromArchiveBytes(
          _forgeDeclaredUncompressedSize(bigMetaZip, 32),
        ),
        throwsFormatException,
      );

      // 2. Total uncompressed size > maxExtractTotalBytes (256MB) rejected by decodeZipSafe
      final hugeArchive = Archive()
        ..addFile(
          ArchiveFile.bytes(
            ZipPackageMeta.entryName,
            okMeta.toUtf8Json(),
          ),
        );
      final chunk = Uint8List(32 * 1024 * 1024);
      for (var i = 0; i < 9; i++) {
        hugeArchive.addFile(ArchiveFile.bytes('pad_$i.bin', chunk));
      }
      expect(
        () => ZipPackageMeta.fromArchiveBytes(_encodeWithDeflate(hugeArchive)),
        throwsFormatException,
      );

      // 3. Traversal and symlink metadata entries are ignored (returns null)
      final unsafeArchive = Archive()
        ..addFile(
          ArchiveFile.bytes('../${ZipPackageMeta.entryName}', okMeta.toUtf8Json()),
        );
      final symMeta = ArchiveFile(
        ZipPackageMeta.entryName,
        okMeta.toUtf8Json().length,
        okMeta.toUtf8Json(),
      )
        ..mode = 0xa1ff
        ..symbolicLink = '/etc/passwd';
      unsafeArchive.addFile(symMeta);
      expect(
        ZipPackageMeta.fromArchiveBytes(_encodeWithDeflate(unsafeArchive)),
        isNull,
      );
    });

    test('AppUpdateInstaller.extractZip rejects bombs, symlinks, and traversal entries', () async {
      final temp = await Directory.systemTemp.createTemp('upd_zip_sec_');
      addTearDown(() async {
        if (await temp.exists()) await temp.delete(recursive: true);
      });
      final installer = AppUpdateInstaller();

      // Valid archive extraction succeeds and resolves payload root
      final validArchive = Archive()
        ..addFile(ArchiveFile.bytes('Release/mcp_hub.exe', utf8.encode('EXE')))
        ..addFile(ArchiveFile.bytes('Release/data/app.so', utf8.encode('SO')));
      final validZip = File(p.join(temp.path, 'valid.zip'))
        ..writeAsBytesSync(_encodeWithDeflate(validArchive));
      final extracted = await installer.extractZip(validZip);
      addTearDown(() async {
        if (p.basename(extracted.path).startsWith('mcp_hub_update_') &&
            await extracted.exists()) {
          await extracted.delete(recursive: true);
        } else if (p
                .basename(extracted.parent.path)
                .startsWith('mcp_hub_update_') &&
            await extracted.parent.exists()) {
          await extracted.parent.delete(recursive: true);
        }
      });
      final payloadRoot = await AppUpdateInstaller.resolveWindowsPayloadRoot(
        extracted,
        exeFileName: 'mcp_hub.exe',
      );
      expect(
        File(p.join(payloadRoot.path, 'mcp_hub.exe')).readAsStringSync(),
        'EXE',
      );
      expect(
        File(p.join(payloadRoot.path, 'data', 'app.so')).readAsStringSync(),
        'SO',
      );

      // 1. Entry count bomb (> maxEntries)
      final manyArchive = Archive();
      for (var i = 0; i < 6; i++) {
        manyArchive.addFile(ArchiveFile.bytes('f$i.txt', [1]));
      }
      final manyZip = File(p.join(temp.path, 'many.zip'))
        ..writeAsBytesSync(_encodeWithDeflate(manyArchive));
      await expectLater(
        installer.extractZip(manyZip, maxEntries: 5),
        throwsFormatException,
      );

      // 2. Total size bomb & forged-header deflate bomb
      final bigArchive = Archive()
        ..addFile(ArchiveFile.bytes('big.bin', Uint8List(64 * 1024)));
      final bigBytes = _encodeWithDeflate(bigArchive);
      final bigZip = File(p.join(temp.path, 'big.zip'))
        ..writeAsBytesSync(bigBytes);
      await expectLater(
        installer.extractZip(bigZip, maxTotalBytes: 8 * 1024),
        throwsFormatException,
      );
      final forgedZip = File(p.join(temp.path, 'forged.zip'))
        ..writeAsBytesSync(_forgeDeclaredUncompressedSize(bigBytes, 16));
      await expectLater(
        installer.extractZip(forgedZip, maxTotalBytes: 8 * 1024),
        throwsFormatException,
      );

      // 3. Symlink entry (mode 0xa1ff & Unix versionMadeBy)
      final symArchive = Archive();
      final sym = ArchiveFile('mcp_hub.exe', 4, '/bin'.codeUnits)
        ..mode = 0xa1ff
        ..symbolicLink = '/bin';
      symArchive.addFile(sym);
      final symBytes = _encodeWithDeflate(symArchive);
      final symZip = File(p.join(temp.path, 'sym.zip'))
        ..writeAsBytesSync(symBytes);
      await expectLater(installer.extractZip(symZip), throwsFormatException);
      final unixSymZip = File(p.join(temp.path, 'unix_sym.zip'))
        ..writeAsBytesSync(_patchCentralDirVersionMadeByUnix(symBytes));
      await expectLater(
        installer.extractZip(unixSymZip),
        throwsFormatException,
      );

      // 4. Traversal entries (files & directory entries)
      for (final badPath in [
        '../escape.txt',
        'sub/../../escape.txt',
        '/abs.txt',
        'C:/drive.txt',
        r'..\win.txt',
      ]) {
        final travZip = File(p.join(temp.path, 'trav_${badPath.hashCode}.zip'))
          ..writeAsBytesSync(
            _encodeWithDeflate(Archive()..addFile(ArchiveFile.bytes(badPath, [1]))),
          );
        await expectLater(installer.extractZip(travZip), throwsFormatException);
      }
      final travDirArchive = Archive()
        ..addFile(ArchiveFile.directory('../evil_dir/'));
      final travDirZip = File(p.join(temp.path, 'trav_dir.zip'))
        ..writeAsBytesSync(_encodeWithDeflate(travDirArchive));
      await expectLater(
        installer.extractZip(travDirZip),
        throwsFormatException,
      );
    });
  });

  group('Path traversal root-jails (2 bypasses)', () {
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

    test('SkillWebDavFolderSync._pullLegacyTree blocks traversal and preserves existing localDir on failure', () async {
      final temp = await Directory.systemTemp.createTemp('legacy_jail_test_');
      addTearDown(() async {
        if (await temp.exists()) await temp.delete(recursive: true);
      });

      final localDir = Directory(p.join(temp.path, 'skills_cache'))
        ..createSync();
      final existingFile = File(p.join(localDir.path, 'existing.md'))
        ..writeAsStringSync('keep-me');

      // 1. Remote traversal entry is rejected and existing localDir stays intact
      for (final evilName in [
        '../escape.md',
        r'..\escape.md',
        'sub/../../escape.md',
        '/abs.md',
        'C:/evil.md',
        'bad:colon.md',
        'nul\x00byte.md',
      ]) {
        final client = _FakeLegacyWebDavClient(
          dirs: {
            '/AgentHub/skills/cursor': [
              webdav.File(
                name: evilName,
                path: '/AgentHub/skills/cursor/evil',
                isDir: false,
              ),
            ],
          },
          fileBodies: {
            '/AgentHub/skills/cursor/evil': Uint8List.fromList(
              utf8.encode('pwned'),
            ),
          },
        );
        final sync = SkillWebDavFolderSync(
          zipTransfer: _LegacyOnlyTransfer(client),
          syncStateStore: PackageSyncStateStore(),
        );
        await expectLater(
          sync.pullFolder(
            client: client,
            config: cfg,
            resourceWireName: 'skills',
            targetWireName: 'cursor',
            localDir: localDir.path,
            force: true,
          ),
          throwsFormatException,
        );
        expect(existingFile.existsSync(), isTrue);
        expect(existingFile.readAsStringSync(), 'keep-me');
        expect(File(p.join(temp.path, 'escape.md')).existsSync(), isFalse);
      }

      // 2. Mid-download failure rolls back staging and never deletes localDir
      final failingClient = _FakeLegacyWebDavClient(
        dirs: {
          '/AgentHub/skills/cursor': [
            webdav.File(
              name: 'first.md',
              path: '/AgentHub/skills/cursor/first.md',
              isDir: false,
            ),
            webdav.File(
              name: 'second.md',
              path: '/AgentHub/skills/cursor/second.md',
              isDir: false,
            ),
          ],
        },
        fileBodies: {
          '/AgentHub/skills/cursor/first.md': Uint8List.fromList(
            utf8.encode('one'),
          ),
        },
        failOnReadFileRemote: '/AgentHub/skills/cursor/second.md',
      );
      final failingSync = SkillWebDavFolderSync(
        zipTransfer: _LegacyOnlyTransfer(failingClient),
        syncStateStore: PackageSyncStateStore(),
      );
      await expectLater(
        failingSync.pullFolder(
          client: failingClient,
          config: cfg,
          resourceWireName: 'skills',
          targetWireName: 'cursor',
          localDir: localDir.path,
          force: true,
        ),
        throwsA(isA<HttpException>()),
      );
      expect(existingFile.existsSync(), isTrue);
      expect(existingFile.readAsStringSync(), 'keep-me');
      expect(
        temp
            .listSync()
            .where((e) => p.basename(e.path).startsWith('.mcp_hub_legacy')),
        isEmpty,
      );

      // 3. Valid legacy tree succeeds and swaps atomically
      final goodClient = _FakeLegacyWebDavClient(
        dirs: {
          '/AgentHub/skills/cursor': [
            webdav.File(
              name: 'demo',
              path: '/AgentHub/skills/cursor/demo',
              isDir: true,
            ),
          ],
          '/AgentHub/skills/cursor/demo': [
            webdav.File(
              name: 'SKILL.md',
              path: '/AgentHub/skills/cursor/demo/SKILL.md',
              isDir: false,
            ),
          ],
        },
        fileBodies: {
          '/AgentHub/skills/cursor/demo/SKILL.md': Uint8List.fromList(
            utf8.encode('# ok'),
          ),
        },
      );
      final goodSync = SkillWebDavFolderSync(
        zipTransfer: _LegacyOnlyTransfer(goodClient),
        syncStateStore: PackageSyncStateStore(),
      );
      final res = await goodSync.pullFolder(
        client: goodClient,
        config: cfg,
        resourceWireName: 'skills',
        targetWireName: 'cursor',
        localDir: localDir.path,
        force: true,
      );
      expect(res.fileCount, 1);
      expect(
        File(p.join(localDir.path, 'demo', 'SKILL.md')).readAsStringSync(),
        '# ok',
      );
      expect(existingFile.existsSync(), isFalse);
    });

    test('RepoName.isValidServerId and RepoName.isValidRepoUrl enforce safe boundaries', () {
      for (final valid in ['demo', 'mcp-server', 'foo_bar.v1', 'hubMCP', 'console', 'null']) {
        expect(RepoName.isValidServerId(valid), isTrue, reason: valid);
      }
      for (final invalid in [
        '',
        '.',
        '..',
        'demo.',
        'demo ',
        '../evil',
        'a/b',
        r'a\b',
        'C:foo',
        'bad\x00id',
        'con',
        'CON',
        'Con.txt',
        'PRN',
        'aux.json',
        'NUL',
        'nul.db',
        'COM1',
        'com9.exe',
        'LPT1',
        'lpt9.json',
        '-leading-dash',
      ]) {
        expect(RepoName.isValidServerId(invalid), isFalse, reason: invalid);
      }

      for (final validUrl in [
        'https://github.com/org/repo.git',
        'ssh://git@github.com/org/repo.git',
        'git@github.com:org/repo.git',
      ]) {
        expect(RepoName.isValidRepoUrl(validUrl), isTrue, reason: validUrl);
      }
      for (final badUrl in [
        '',
        'http://github.com/org/repo.git',
        'file:///etc/passwd',
        'ext::sh -c id',
        'fd::1',
        '-u/tmp/evil',
        '--upload-pack=evil',
        'git@-host:org/repo.git',
        'git@github.com:org/../repo.git',
        'https://github.com/org/bad space.git',
        'https://github.com/org/bad\n.git',
      ]) {
        expect(RepoName.isValidRepoUrl(badUrl), isFalse, reason: badUrl);
      }
    });

    test('CatalogSyncMapper.fromSyncable and McpRepoService.clone block invalid IDs and unsafe URLs', () async {
      final temp = await Directory.systemTemp.createTemp('repo_jail_test_');
      addTearDown(() async {
        if (await temp.exists()) await temp.delete(recursive: true);
      });

      await McpPaths.withProfile(temp, () async {
        for (final badId in ['../evil', 'CON', 'nul.json', 'a/b', r'a\b', 'demo.']) {
          expect(
            () => CatalogSyncMapper.fromSyncable(
              SyncableServer(
                id: badId,
                name: 'Bad',
                transport: 'stdio',
                updatedAt: 1,
                command: 'echo',
              ),
            ),
            throwsFormatException,
          );

          final repoSvc = McpRepoService();
          final cloneRes = await repoSvc.clone(
            id: badId,
            repoUrl: 'https://github.com/org/repo.git',
          );
          expect(cloneRes.ok, isFalse);
          expect(Directory(McpPaths.serversRoot).existsSync(), isFalse);
        }

        final repoSvc = McpRepoService();
        for (final badUrl in [
          'file:///etc/passwd',
          'ext::sh -c id',
          'http://github.com/org/repo.git',
          '--upload-pack=evil',
        ]) {
          final cloneRes = await repoSvc.clone(
            id: 'valid-id',
            repoUrl: badUrl,
          );
          expect(cloneRes.ok, isFalse);
          expect(Directory(McpPaths.serversRoot).existsSync(), isFalse);
        }
      });
    });
  });
}

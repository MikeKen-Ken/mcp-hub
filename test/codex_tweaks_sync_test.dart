import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mcp_hub/features/codex_tweaks/codex_tweaks_sync.dart';
import 'package:mcp_hub/webdav/webdav_config.dart';
import 'package:path/path.dart' as p;

void main() {
  late Directory temp;
  late CodexTweaksSync a, b;
  setUp(() async {
    temp = await Directory.systemTemp.createTemp('agy-tmp-ctken-test-');
    a = CodexTweaksSync(Directory(p.join(temp.path, 'source')));
    b = CodexTweaksSync(Directory(p.join(temp.path, 'target')));
    final dir = a.target;
    await Directory(p.join(dir.path, 'src')).create(recursive: true);
    await File(p.join(dir.path, 'package.json')).writeAsString(
      jsonEncode({
        'name': 'ct-ken',
        'version': '0.15.3',
        'codexTweaks': {
          'apiVersion': 3,
          'entrypoints': {'renderer': 'src/index.js', 'node': 'src/node.js'},
        },
      }),
    );
    for (final key in [
      'src/index.js',
      'src/node.js',
      'src/style.css',
      'README.md',
      'src/private.json',
      'account.json',
    ]) {
      await File(p.join(dir.path, key)).writeAsString('example');
    }
  });
  tearDown(() async {
    if (temp.parent.absolute.path == Directory.systemTemp.absolute.path &&
        p.basename(temp.path).startsWith('agy-tmp-ctken-test-')) {
      await temp.delete(recursive: true);
    }
  });
  test(
    'two computers via loopback WebDAV, no account files, upload/readback and conflict',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      Uint8List? cloud;
      int writes = 0;
      String? destination;
      server.listen((r) async {
        final response = r.response;
        switch (r.method) {
          case 'OPTIONS':
            response.statusCode = 200;
          case 'GET':
            if (cloud == null) {
              response.statusCode = 404;
            } else {
              response.add(cloud!);
            }
          case 'MKCOL':
            response.statusCode = 201;
          case 'PUT':
            writes++;
            destination = r.uri.path;
            final data = BytesBuilder();
            await for (final chunk in r) {
              data.add(chunk);
            }
            cloud = data.takeBytes();
            response.statusCode = 201;
          default:
            response.statusCode = 405;
        }
        await response.close();
      });
      final config = WebDavConfig.empty.copyWith(
        enabled: true,
        serverUrl: 'http://127.0.0.1:${server.port}',
        username: 'local',
        password: 'test',
      );
      expect(await a.remote(config), isNull);
      final local = (await a.local())!;
      expect(local.count, 5);
      await a.upload(config, local, null);
      expect(destination, '/AgentHub/codex-tweaks-ct-ken.zip');
      expect(writes, 1);
      final data = (await b.remote(config))!;
      expect(data.fingerprint, local.fingerprint);
      expect(await b.apply(data, null), isNull);
      expect((await b.local())!.fingerprint, local.fingerprint);
      expect(
        await File(p.join(b.target.path, 'account.json')).exists(),
        isFalse,
      );
      expect(
        await File(p.join(b.target.path, 'src', 'private.json')).exists(),
        isFalse,
      );
      await expectLater(
        a.upload(config, local, null),
        throwsA(isA<CodexSyncConflict>()),
      );
      expect(writes, 1);
    },
  );
  test(
    'changed destination is preserved, replacement creates recoverable backup',
    () async {
      final source = (await a.local())!;
      await b.apply(source, null);
      final file = File(p.join(b.target.path, 'src', 'index.js'));
      await file.writeAsString('locally changed');
      await expectLater(
        b.apply(source, source.fingerprint),
        throwsA(isA<CodexSyncConflict>()),
      );
      expect(await file.readAsString(), 'locally changed');
      final changed = (await b.local())!;
      final backup = await b.apply(source, changed.fingerprint);
      expect(
        (await CodexPackage.read(Directory(backup!)))!.fingerprint,
        changed.fingerprint,
      );
      expect((await b.local())!.fingerprint, source.fingerprint);
    },
  );
  test('foreign manifest and unsafe archive entries rejected', () async {
    final source = (await a.local())!;
    for (final path in [
      '../x.js',
      'src/a/b.js',
      'node_modules/x.js',
      'src/notes.json',
      'src/INDEX.js',
    ]) {
      final zip = ZipDecoder().decodeBytes(source.zip());
      zip.addFile(ArchiveFile(path, 1, [97]));
      expect(
        () => CodexPackage.unpack(ZipEncoder().encodeBytes(zip)),
        throwsFormatException,
      );
    }
    final manifest = File(p.join(a.target.path, 'package.json'));
    await manifest.writeAsString(
      (await manifest.readAsString()).replaceFirst('ct-ken', 'other'),
    );
    await expectLater(a.local(), throwsFormatException);
  });

  Future<Process> startCwdLocker(String dirPath) {
    final systemRoot = Platform.environment['SystemRoot'];
    final exe = (systemRoot != null && systemRoot.isNotEmpty)
        ? p.join(systemRoot, 'System32', 'findstr.exe')
        : 'findstr.exe';
    return Process.start(exe, const ['^'], workingDirectory: dirPath);
  }

  Future<CodexPackage> buildV2Package(Directory dir) async {
    await Directory(p.join(dir.path, 'src')).create(recursive: true);
    await File(p.join(dir.path, 'package.json')).writeAsString(
      jsonEncode({
        'name': 'ct-ken',
        'version': '0.16.0',
        'codexTweaks': {
          'apiVersion': 3,
          'entrypoints': {'renderer': 'src/index.js', 'node': 'src/node.js'},
        },
      }),
    );
    await File(p.join(dir.path, 'src', 'index.js')).writeAsString('v2-index');
    await File(p.join(dir.path, 'src', 'node.js')).writeAsString('v2-node');
    await File(p.join(dir.path, 'src', 'style.css')).writeAsString('v2-style');
    await File(p.join(dir.path, 'src', 'extra.js')).writeAsString('v2-extra');
    await File(p.join(dir.path, 'README.md')).writeAsString('v2-readme');
    return (await CodexPackage.read(dir))!;
  }

  test(
    'apply falls back to verified in-place replacement when target directory is CWD-locked',
    () async {
      final v1Stage = Directory(p.join(temp.path, 'v1_stage'));
      final v2Stage = Directory(p.join(temp.path, 'v2_stage'));
      await Directory(p.join(v1Stage.path, 'src')).create(recursive: true);
      await File(p.join(v1Stage.path, 'package.json')).writeAsString(
        jsonEncode({
          'name': 'ct-ken',
          'version': '0.15.3',
          'codexTweaks': {
            'apiVersion': 3,
            'entrypoints': {'renderer': 'src/index.js', 'node': 'src/node.js'},
          },
        }),
      );
      await File(p.join(v1Stage.path, 'src', 'index.js'))
          .writeAsString('v1-index');
      await File(p.join(v1Stage.path, 'src', 'node.js'))
          .writeAsString('v1-node');
      await File(p.join(v1Stage.path, 'src', 'style.css'))
          .writeAsString('v1-style');
      await File(p.join(v1Stage.path, 'src', 'legacy.js'))
          .writeAsString('v1-legacy');
      await File(p.join(v1Stage.path, 'README.md')).writeAsString('v1-readme');
      final v1 = (await CodexPackage.read(v1Stage))!;
      final v2 = await buildV2Package(v2Stage);

      await b.apply(v1, null);
      final accountFile = File(p.join(b.target.path, 'account.json'));
      await accountFile.writeAsString('keep-local-account');

      final locker = await startCwdLocker(b.target.path);
      try {
        final backup = await b.apply(v2, v1.fingerprint);
        expect(backup, isNotNull);
        expect(
          (await CodexPackage.read(Directory(backup!)))!.fingerprint,
          v1.fingerprint,
        );
        expect((await b.local())!.fingerprint, v2.fingerprint);
        expect(
          await File(p.join(b.target.path, 'src', 'legacy.js')).exists(),
          isFalse,
        );
        expect(
          await File(p.join(b.target.path, 'src', 'extra.js')).exists(),
          isTrue,
        );
        expect(
          await File(p.join(b.target.path, 'src', 'index.js')).readAsString(),
          'v2-index',
        );
        expect(await accountFile.readAsString(), 'keep-local-account');
      } finally {
        locker.kill();
        await locker.exitCode;
      }
    },
    skip: !Platform.isWindows,
  );

  test(
    'in-place fallback enforces conflict check and rolls back on partial file lock failure',
    () async {
      final v1Stage = Directory(p.join(temp.path, 'v1_rb'));
      final v2Stage = Directory(p.join(temp.path, 'v2_rb'));
      await Directory(p.join(v1Stage.path, 'src')).create(recursive: true);
      await File(p.join(v1Stage.path, 'package.json')).writeAsString(
        jsonEncode({
          'name': 'ct-ken',
          'version': '0.15.3',
          'codexTweaks': {
            'apiVersion': 3,
            'entrypoints': {'renderer': 'src/index.js', 'node': 'src/node.js'},
          },
        }),
      );
      await File(p.join(v1Stage.path, 'src', 'index.js'))
          .writeAsString('v1-index');
      await File(p.join(v1Stage.path, 'src', 'node.js'))
          .writeAsString('v1-node');
      await File(p.join(v1Stage.path, 'src', 'style.css'))
          .writeAsString('v1-style');
      await File(p.join(v1Stage.path, 'src', 'legacy.js'))
          .writeAsString('v1-legacy');
      await File(p.join(v1Stage.path, 'README.md')).writeAsString('v1-readme');
      final v1 = (await CodexPackage.read(v1Stage))!;
      final v2 = await buildV2Package(v2Stage);

      await b.apply(v1, null);
      final locker = await startCwdLocker(b.target.path);
      try {
        await expectLater(
          b.apply(v2, 'wrong-fingerprint'),
          throwsA(isA<CodexSyncConflict>()),
        );
        expect((await b.local())!.fingerprint, v1.fingerprint);
        final hubBackups = Directory(p.join(b.root.path, 'HubBackups'));
        expect(await hubBackups.list().isEmpty, isTrue);

        final indexFile = File(p.join(b.target.path, 'src', 'index.js'));
        final lockedHandle = await indexFile.open(
          mode: FileMode.writeOnlyAppend,
        );
        try {
          await expectLater(
            b.apply(v2, v1.fingerprint),
            throwsA(isA<FileSystemException>()),
          );
        } finally {
          await lockedHandle.close();
        }
        expect(
          await File(p.join(b.target.path, 'src', 'legacy.js')).exists(),
          isTrue,
        );
        expect(
          await File(p.join(b.target.path, 'src', 'extra.js')).exists(),
          isFalse,
        );
        expect((await b.local())!.fingerprint, v1.fingerprint);
        expect(await hubBackups.list().isEmpty, isTrue);
      } finally {
        locker.kill();
        await locker.exitCode;
      }
    },
    skip: !Platform.isWindows,
  );
}

import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'package:mcp_hub/features/skill_sync/cursor_hooks_bundle.dart';
import 'package:mcp_hub/common/writable_temp.dart';
import 'package:mcp_hub/features/antigravity_plugins/antigravity_config_sync.dart';
import 'dart:typed_data';
import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:path/path.dart' as p;
import 'package:mcp_hub/features/codex_tweaks/codex_tweaks_sync.dart';
import 'package:mcp_hub/features/config_backup/auto_backup_settings.dart';
import 'package:mcp_hub/features/hub_configuration/client_resources.dart';
import 'package:mcp_hub/features/hub_configuration/portable_sync.dart';
import 'package:mcp_hub/features/hub_configuration/portable_settings.dart';
import 'package:mcp_hub/features/hub_configuration/hub_configuration_result.dart';
import 'package:mcp_hub/models/mcp_server_entry.dart';
import 'package:mcp_hub/models/mcp_transport.dart';
import 'package:mcp_hub/webdav/package_sync_state_store.dart';
import 'package:mcp_hub/webdav/webdav_config.dart';
import 'package:mcp_hub/webdav/catalog_sync_mapper.dart';
import 'package:mcp_hub/webdav/webdav_zip_transfer.dart';

void main() {
  test(
    'concurrent resource staging and downloads have distinct paths',
    () async {
      final paths = <String>{};
      addTearDown(() async {
        for (final path in paths) {
          if (!p.basename(path).startsWith('agy-tmp-unique-')) continue;
          if (await File(path).exists()) {
            await File(path).delete();
          }
          if (await Directory(path).exists()) {
            await Directory(path).delete();
          }
        }
      });
      await Future.wait(
        List.generate(96, (i) async {
          final item = i.isEven
              ? await WritableTemp.createFile('agy-tmp-unique-', '.zip')
              : await WritableTemp.createDir('agy-tmp-unique-');
          paths.add(item.path);
        }),
      );
      expect(paths.length, 96);
    },
  );
  test(
    'Antigravity config filters embedded environment and keeps local values',
    () {
      const source =
          '{"userSettings":{"env":{"A":"source"},"theme":"dark"},"webdav":{"password":"source"}}';
      final clean = AntigravityConfigSync.sanitizeConfigJsonForExport(source);
      expect(clean, isNot(contains('source')));
      final restored = AntigravityConfigSync.applyConfigJsonToTarget(
        sourceRaw: clean,
        existingTargetRaw: '{"userSettings":{"env":{"A":"destination"}}}',
      );
      expect(restored, contains('destination'));
      expect(restored, contains('dark'));
    },
  );
  late Directory temp;
  setUp(() async {
    temp = await Directory.systemTemp.createTemp('agy-tmp-hub-portable-');
    SharedPreferences.setMockInitialValues({
      'webdav': 'private-endpoint',
      PortableSettings.selection: '{"demo":false}',
    });
  });
  tearDown(() async {
    if (temp.parent.absolute.path == Directory.systemTemp.absolute.path &&
        p.basename(temp.path).startsWith('agy-tmp-hub-portable-')) {
      await temp.delete(recursive: true);
    }
  });
  test(
    'hooks omit nested env and restore by command, conflicting files rejected',
    () async {
      final home = p.join(temp.path, 'client');
      await Directory(home).create();
      final file = File(p.join(home, 'hooks.json'));
      final c = ClientResources({
        'cursor/hooks.json': file.path,
        'cursor/commands': p.join(home, 'commands'),
      }, temp);
      await file.writeAsString(
        '{"items":[{"command":"a","env":{"TOKEN":"secret-a"}},{"command":"b"}],"list":[[{"env":{"X":"secret-b"}}]]}',
      );
      final all = await c.collect();
      expect(utf8.decode(all.values.single), isNot(contains('secret')));
      final zip = c.pack(all, null);
      await file.writeAsString(
        '{"items":[{"command":"b"},{"command":"a","env":{"TOKEN":"local"}}]}',
      );
      await c.restore(zip);
      expect(jsonDecode(await file.readAsString())['items'][0]['env'], {
        'TOKEN': 'local',
      });
      expect(await c.restore(zip), 0);
      expect(
        () => c.pack({
          'cursor/commands/file.md': Uint8List(0),
          'cursor/commands/FILE.md': Uint8List(0),
        }, null),
        throwsFormatException,
      );
    },
  );
  test(
    'two devices, manual Hub transfer, no secret values, repeats, missing Codex, bad archive',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final cloud = <String, Uint8List>{};
      final requests = <String>[];
      final versions = <String, int>{};
      var strong = true;
      final states = PackageSyncStateStore();
      server.listen((r) async {
        final key = p.posix.basename(r.uri.path);
        requests.add('${r.method} $key');
        final res = r.response;
        switch (r.method) {
          case 'OPTIONS':
            res.statusCode = 200;
          case 'PROPFIND':
            res.statusCode = 207;
            res.headers.contentType = ContentType('application', 'xml');
            res.write('<d:multistatus xmlns:d="DAV:">');
            for (final name in ['', ...cloud.keys]) {
              res.write(
                '<d:response><d:href>/AgentHub/$name</d:href><d:propstat><d:prop><d:displayname>$name</d:displayname><d:getetag>${strong ? "" : "W/"}"v${versions[name]}"</d:getetag><d:resourcetype>${name.isEmpty ? "<d:collection/>" : ""}</d:resourcetype></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>',
              );
            }
            res.write('</d:multistatus>');
          case 'MKCOL':
            res.statusCode = 201;
          case 'GET':
            if (cloud[key] == null) {
              res.statusCode = 404;
            } else {
              res.add(cloud[key]!);
            }
          case 'PUT':
            final data = BytesBuilder();
            await for (final chunk in r) {
              data.add(chunk);
            }
            cloud[key] = data.takeBytes();
            versions[key] = (versions[key] ?? 0) + 1;
            res.statusCode = 201;
          default:
            res.statusCode = 405;
        }
        await res.close();
      });
      final cfg = WebDavConfig.empty.copyWith(
        enabled: true,
        serverUrl: 'http://127.0.0.1:${server.port}',
        username: 'local',
        password: 'webdav-local-only',
      );
      final a = p.join(temp.path, 'A'), b = p.join(temp.path, 'B');
      Future<void> put(String file, String data) async {
        await File(file).parent.create(recursive: true);
        await File(file).writeAsString(data);
      }

      for (final home in [a, b]) {
        await Directory(p.join(home, 'repo')).create(recursive: true);
        await Directory(p.join(home, 'opencode')).create();
        await put(
          p.join(home, 'cursor', 'commands', 'same.md'),
          home == a ? 'cursor' : 'old',
        );
      }
      await put(p.join(a, 'opencode', 'commands', 'same.md'), 'opencode');
      await put(p.join(a, 'cursor', 'commands', '.env'), 'private-file');
      await put(p.join(a, 'cursor', 'commands', 'auth.json'), 'private-file');
      await put(p.join(a, 'cursor', 'commands', 'mcp.json'), 'private-file');
      final local = McpServerEntry(
        id: 's1',
        name: 'demo',
        transport: McpTransport.stdio,
        env: const {'KEY': 'first-secret', 'TOKEN': 'missing-secret'},
        enabled: true,
        autoStart: true,
        cwd: p.join(a, 'repo'),
        localPath: p.join(a, 'repo'),
      );
      final doc = CatalogSyncMapper.toDocument([local]);
      expect(jsonEncode(doc.toJson()), isNot(contains('secret')));
      var target = CatalogSyncMapper.applyDocument(
        local: [
          local.copyWith(
            env: {'KEY': 'second-secret'},
            enabled: false,
            autoStart: false,
          ),
        ],
        doc: doc,
      );
      final prefs = await SharedPreferences.getInstance();
      const opts = AutoBackupSettings(
        intervalMinutes: 33,
        directory: 'private-backup',
      );
      var targetOpts = const AutoBackupSettings(directory: 'device-B');
      final sourceTweak = CodexTweaksSync(Directory(p.join(a, 'Tweaks')));
      await put(
        p.join(sourceTweak.target.path, 'package.json'),
        jsonEncode({
          'name': 'ct-ken',
          'version': '0.16.0',
          'codexTweaks': {
            'apiVersion': 3,
            'entrypoints': {'renderer': 'src/index.js', 'node': 'src/node.js'},
          },
        }),
      );
      for (final name in ['index.js', 'node.js', 'style.css']) {
        await put(p.join(sourceTweak.target.path, 'src', name), 'ok');
      }
      for (final id in [
        'ct-ken-cloud',
        'ct-ken-privacy',
        'ct-ken-next',
        'unrelated',
      ]) {
        final dir = p.join(sourceTweak.target.parent.path, id);
        await put(
          p.join(dir, 'package.json'),
          jsonEncode({
            'name': id,
            'version': '1.0.0',
            'codexTweaks': {
              'apiVersion': 3,
              'entrypoints': {'renderer': 'src/index.js'},
            },
          }),
        );
        for (final name in ['index.js', 'style.css']) {
          await put(p.join(dir, 'src', name), id);
        }
      }
      bool codex = true;
      var starts = 0;
      Map appearance = {};
      ClientResources files(String home) => ClientResources({
        for (final name in ['cursor', 'opencode'])
          '$name/commands': p.join(home, name, 'commands'),
      }, Directory(p.join(home, 'backup')));
      PortableSync machine(String home) => PortableSync(
        syncStates: states,
        transfer: WebDavZipTransfer(),
        clients: files(home),
        capture: () async => {
          'ui': PortableSettings.exportUi(prefs, opts),
          'servers': PortableSettings(home).exportServers([local]),
        },
        restore: (data) async {
          final rawServers = data['servers'];
          if (rawServers is Map) {
            target = PortableSettings(home).restoreServers(target, rawServers);
          }
          final rawUi = data['ui'];
          if (rawUi is Map) {
            targetOpts = await PortableSettings.restoreUi(
              prefs,
              rawUi,
              targetOpts,
            );
          }
        },
        hasCodex: () async => codex,
        tweaks: CodexTweaksSync(Directory(p.join(home, 'Tweaks'))),
        tray: ({bool? apply}) async {
          if (apply == true) starts++;
          return 'tray';
        },
        readAppearance: () async => {
          'hours': 72,
          'colors': {'k22': '#123456', 'name': 'private-file'},
          'account': 'private-file',
        },
        writeAppearance: (map) async {
          appearance = map;
        },
      );
      const base = HubConfigurationResult(
        ok: true,
        catalogOk: true,
        message: 'base',
      );
      final uploaded = await machine(a).run(cfg, true, base);
      expect(uploaded.ok, isTrue, reason: uploaded.message);
      expect(cloud.length, 8);
      expect(cloud.keys, isNot(contains('codex-tweaks-unrelated.zip')));
      expect(uploaded.message, contains('ct-ken-next'));
      Future<void> repeatUpload({int? pushed}) async {
        requests.clear();
        final result = await machine(a).run(cfg, true, base);
        expect(result.ok, isTrue, reason: result.message);
        if (pushed != null) expect(result.pushedFiles, pushed);
      }

      await states.load();
      await repeatUpload(pushed: 0);
      expect(requests.where((s) => s.startsWith('PROPFIND')), hasLength(1));
      expect(
        requests.where((s) => s.startsWith('GET ') || s.startsWith('PUT ')),
        isEmpty,
      );
      const clientZip = 'client-resources-v1.zip';
      versions[clientZip] = 10;
      await repeatUpload();
      expect(requests.where((s) => s.startsWith('GET ')), ['GET $clientZip']);
      expect(requests.where((s) => s.startsWith('PUT ')), isEmpty);
      cloud.remove(clientZip);
      await repeatUpload(pushed: 2);
      expect(requests.where((s) => s.startsWith('PUT ')), ['PUT $clientZip']);
      // Growth is measured on the transmitted ZIP. Report relative sources,
      // never a local path. An unchanged retry should not alert again.
      final command = p.join(a, 'cursor', 'commands', 'same.md');
      final random = Random(42);
      await File(command).writeAsBytes(
        List.generate(8192, (_) => random.nextInt(256)),
      );
      final grown = await machine(a).run(cfg, true, base);
      expect(grown.ok, isTrue, reason: grown.message);
      expect(grown.message, startsWith('⚠'));
      expect(grown.message, contains(clientZip));
      expect(grown.message, contains('cursor/commands/same.md'));
      expect(grown.message, isNot(contains(temp.path)));
      final unchanged = await machine(a).run(cfg, true, base);
      expect(unchanged.message, isNot(contains('⚠')));
      await put(command, 'cursor');
      await repeatUpload(pushed: 2);
      final sourceJs = p.join(sourceTweak.target.path, 'src', 'index.js');
      await put(sourceJs, 'updated');
      await repeatUpload(pushed: 4);
      expect(requests.where((s) => s.startsWith('PUT ')), [
        'PUT codex-tweaks-ct-ken.zip',
      ]);
      await put(sourceJs, 'ok');
      strong = false;
      await repeatUpload();
      expect(requests, contains('GET $clientZip'));
      expect(requests, contains('GET codex-tweaks-ct-ken-cloud.zip'));
      strong = true;
      final text = cloud.entries
          .where((e) => e.key.endsWith('.json'))
          .map((e) => utf8.decode(e.value))
          .join();
      for (final value in ['secret', 'private-', 'webdav-local-only']) {
        expect(text, isNot(contains(value)));
      }
      expect(text, contains('TOKEN'));
      final bytes = cloud['client-resources-v1.zip']!;
      expect(files(b).unpack(bytes).length, 2);
      codex = false;
      final downloaded = await machine(b).run(cfg, false, base);
      expect(downloaded.ok, isTrue, reason: downloaded.message);
      expect(starts, 0);
      expect(Directory(p.join(b, 'Tweaks')).existsSync(), false);
      expect(targetOpts.intervalMinutes, 33);
      expect(targetOpts.directory, 'device-B');
      expect(target.single.env, {'KEY': 'second-secret'});
      expect(target.single.requiredEnvNames, ['KEY', 'TOKEN']);
      expect(target.single.enabled && target.single.autoStart, true);
      expect(target.single.cwd, p.join(b, 'repo'));
      expect(target.single.localPath, p.join(b, 'repo'));
      expect(McpServerEntry.fromJson(target.single.toJson()).requiredEnvNames, [
        'KEY',
        'TOKEN',
      ]);
      for (final name in ['cursor', 'opencode']) {
        expect(
          await File(p.join(b, name, 'commands', 'same.md')).readAsString(),
          name,
        );
      }
      expect(await files(b).restore(bytes), 0);
      expect(await Directory(p.join(b, 'backup')).list().length, 1);
      codex = true;
      final repeated = await machine(b).run(cfg, false, base);
      expect(repeated.ok, isTrue, reason: repeated.message);
      expect(appearance, {
        'hours': 72,
        'colors': {'k22': '#123456'},
      });
      expect(starts, 1);
      final dest = CodexTweaksSync(Directory(p.join(b, 'Tweaks')));
      for (final id in ['ct-ken-cloud', 'ct-ken-privacy', 'ct-ken-next']) {
        expect(
          await File(
            p.join(dest.target.parent.path, id, 'src', 'index.js'),
          ).readAsString(),
          id,
        );
      }
      expect((await machine(b).run(cfg, false, base)).ok, isTrue);
      expect(
        await Directory(p.join(dest.root.path, 'HubBackups')).list().isEmpty,
        isTrue,
      );
      final original = cloud['codex-tweaks-ct-ken-cloud.zip']!;
      cloud['codex-tweaks-ct-ken-cloud.zip'] =
          cloud['codex-tweaks-ct-ken-next.zip']!;
      final mismatch = await machine(b).run(cfg, false, base);
      expect(mismatch.ok, isFalse);
      expect(mismatch.message, contains('ct-ken-cloud ×'));
      expect(
        await File(
          p.join(dest.target.parent.path, 'ct-ken-cloud', 'src', 'index.js'),
        ).readAsString(),
        'ct-ken-cloud',
      );
      cloud['codex-tweaks-ct-ken-cloud.zip'] = original;
      expect(target.single.env, {'KEY': 'second-secret'});
      cloud['client-resources-v1.zip'] = ZipEncoder().encodeBytes(
        Archive()..addFile(ArchiveFile('cursor/commands/../outside', 1, [0])),
      );
      final partial = await machine(b).run(cfg, false, base);
      expect(partial.partial, true);
      expect(partial.ok, false);
      expect(File(p.join(b, 'cursor', 'outside')).existsSync(), false);
    },
  );
  test(
    'missing hook file and incompatible structures leave local env intact',
    () async {
      final dir = await temp.createTemp('hooks-');
      final cache = await temp.createTemp('cache-');
      final layout = CursorHooksLayout(configDirectory: dir.path);
      final target = File(layout.hooksJsonPath);
      final source = File(p.join(cache.path, 'hooks.json'));
      for (final local in [
        '{"hooks":[{"command":"a","env":{"A":"value"}}]}',
        '{"hooks":{"env":{"A":"value"}}}',
      ]) {
        await target.writeAsString(local);
        for (final content in [
          null,
          local.contains('[') ? '{"hooks":{}}' : '{"hooks":[]}',
        ]) {
          if (content != null) {
            await source.writeAsString(content);
          }
          await expectLater(
            const CursorHooksBundle().applyToLayout(
              bundleDir: cache.path,
              layout: layout,
            ),
            throwsFormatException,
          );
          expect(await target.readAsString(), local);
          if (await source.exists()) {
            await source.delete();
          }
        }
      }
    },
  );
  test('client files cannot leave their resources or erase absent groups', () {
    for (final file in [
      'cursor/commands/../x',
      'cursor/commands/CON',
      'cursor/commands/a:b',
      'cursor/commands/.env.local',
      'codex/skills/x/credentials.json',
      'codex/AGENTS.md/a',
      'opencode/commands/auth.json',
    ]) {
      expect(ClientResources.allowed(file), false, reason: file);
    }
    final c = ClientResources({
      'cursor/commands': 'cursor',
      'opencode/commands': 'opencode',
    }, temp);
    final old = c.pack({'cursor/commands/test.md': utf8.encode('a')}, null);
    expect(
      c
          .unpack(c.pack({'opencode/commands/test.md': utf8.encode('b')}, old))
          .length,
      2,
    );
  });

  test('ClientResources.restore prunes old clients-* backup folders to retention cap', () async {
    final home = p.join(temp.path, 'retention_client');
    final cmds = Directory(p.join(home, 'commands'))..createSync(recursive: true);
    final backupDir = Directory(p.join(temp.path, 'retention_backups'));
    final resources = ClientResources({
      'cursor/commands': cmds.path,
    }, backupDir);

    for (var i = 0; i < 5; i++) {
      final zip = await resources.packAsync({
        'cursor/commands/a.md': Uint8List.fromList(utf8.encode('v$i')),
      }, null);
      expect(await resources.restore(zip), 1);
    }

    final retained = backupDir
        .listSync(followLinks: false)
        .whereType<Directory>()
        .where((d) => p.basename(d.path).startsWith('clients-'))
        .toList();
    expect(retained.length, ClientResources.maxRetainedBackups);
  });

  test('ClientResources.unpack skips retired platform entries and rejects unknown roots', () {
    final resources = ClientResources({
      'cursor/commands': 'cursor',
      'opencode/commands': 'opencode',
    }, temp);
    final legacyArchive = ZipEncoder().encodeBytes(
      Archive()
        ..addFile(ArchiveFile('cursor/commands/ok.md', 2, utf8.encode('ok')))
        ..addFile(
          ArchiveFile('workbuddy/skills/a/SKILL.md', 2, utf8.encode('wb')),
        )
        ..addFile(ArchiveFile('deepseek/AGENTS.md', 3, utf8.encode('dsh')))
        ..addFile(
          ArchiveFile('doubao/skills/b/SKILL.md', 2, utf8.encode('db')),
        ),
    );
    final unpacked = resources.unpack(legacyArchive);
    expect(unpacked.keys, ['cursor/commands/ok.md']);

    final unknownArchive = ZipEncoder().encodeBytes(
      Archive()
        ..addFile(ArchiveFile('evil/skills/a.md', 2, utf8.encode('no'))),
    );
    expect(() => resources.unpack(unknownArchive), throwsFormatException);
  });

  test('P1-05 ClientResources.pack produces deterministic bytes across timestamps', () async {
    final resources = ClientResources({
      'cursor/commands': 'cursor',
      'opencode/commands': 'opencode',
    }, temp);
    final files = {
      'cursor/commands/a.md': Uint8List.fromList(utf8.encode('hello')),
      'opencode/commands/b.md': Uint8List.fromList(utf8.encode('world')),
    };
    final first = resources.pack(files, null);
    await Future<void>.delayed(const Duration(milliseconds: 2100));
    final second = resources.pack(files, null);
    expect(second, equals(first));
  });

  test('PortableSync formats FileSystemException code without leaking paths', () async {
    final secretPath = p.join(temp.path, 'secret-user-folder', 'ct-ken');
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((req) async {
      req.response.statusCode = 404;
      await req.response.close();
    });
    final cfg = WebDavConfig.empty.copyWith(
      enabled: true,
      serverUrl: 'http://127.0.0.1:${server.port}',
      username: 'u',
      password: 'p',
    );
    final failing = PortableSync(
      transfer: WebDavZipTransfer(),
      clients: ClientResources({
        'cursor/commands': p.join(temp.path, 'empty_cmds'),
      }, temp),
      capture: () async => throw PathAccessException(
        secretPath,
        const OSError('sharing violation', 32),
        'Rename failed',
      ),
      restore: (_) async {},
      hasCodex: () async => false,
    );
    const base = HubConfigurationResult(
      ok: true,
      catalogOk: true,
      message: 'base',
    );
    final res = await failing.run(cfg, true, base);
    expect(res.ok, isFalse);
    expect(res.message, contains('PathAccessException, code 32'));
    expect(res.message, isNot(contains('secret-user-folder')));
    expect(res.message, isNot(contains(secretPath)));
  });
}

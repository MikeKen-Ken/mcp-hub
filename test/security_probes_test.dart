import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mcp_hub/common/agent_platforms.dart';
import 'package:mcp_hub/common/resilient_file_ops.dart';
import 'package:mcp_hub/common/writable_temp.dart';
import 'package:mcp_hub/models/mcp_server_entry.dart';
import 'package:mcp_hub/models/mcp_transport.dart';
import 'package:mcp_hub/services/codex_mcp_toml_rewriter.dart';
import 'package:mcp_hub/services/hub_mcp_constants.dart';
import 'package:mcp_hub/services/mcp_client_config.dart';
import 'package:mcp_hub/services/mcp_client_configurator.dart';
import 'package:mcp_hub/services/mcp_paths_io.dart';
import 'package:mcp_hub/services/mcp_repo_service.dart';
import 'package:mcp_hub/services/open_code_jsonc_editor.dart';
import 'package:mcp_hub/services/repo_name.dart';
import 'package:mcp_hub/webdav/catalog_zip_codec.dart';
import 'package:mcp_hub/webdav/webdav_config.dart';
import 'package:mcp_hub/webdav/webdav_zip_transfer.dart';
import 'package:mcp_hub/webdav/zip_directory_codec.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    McpPaths.resetOpenCodePathCache();
  });

  group('OpenCode JSONC comment preservation + .bak', () {
    test('OpenCodeJsoncEditor preserves top-level, sibling, inline comments, CRLF, and migrates legacy entries', () {
      const original = '// Top-level file banner\r\n'
          '{\r\n'
          '  /* Schema reference */\r\n'
          '  "\$schema": "https://opencode.ai/config.json",\r\n'
          '  "theme": "dark", // user theme comment\r\n'
          '  "mcp": {\r\n'
          '    "timeout": 5000,\r\n'
          '    "legacyOne": {\r\n'
          '      "type": "local",\r\n'
          '      "command": ["echo", "legacy"],\r\n'
          '      "enabled": false\r\n'
          '    },\r\n'
          '    "servers": {\r\n'
          '      // Keep user custom server untouched\r\n'
          '      "userCustom": {\r\n'
          '        "type": "local",\r\n'
          '        "command": ["python", "-m", "my_mcp"]\r\n'
          '      },\r\n'
          '      "demo": {\r\n'
          '        "type": "local",\r\n'
          '        "command": ["old-cmd"]\r\n'
          '      },\r\n'
          '      "stale": {\r\n'
          '        "type": "remote",\r\n'
          '        "url": "http://127.0.0.1:9999/mcp"\r\n'
          '      }\r\n'
          '    }\r\n'
          '  }\r\n'
          '}\r\n';

      const demo = McpServerEntry(
        id: 'demo',
        name: 'Demo',
        transport: McpTransport.stdio,
        command: 'node',
        args: ['index.js'],
        enabled: true,
      );
      const added = McpServerEntry(
        id: 'hubMCP',
        name: 'Agent Hub',
        transport: McpTransport.http,
        url: 'http://127.0.0.1:18766/mcp',
        enabled: true,
      );

      final updated = OpenCodeJsoncEditor.upsert(
        original,
        servers: const [demo, added],
        managedIds: const {'demo', 'hubMCP'},
        removeIds: const {'stale'},
        extraHeadersByServerId: const {
          'hubMCP': {'Authorization': 'Bearer secret-token'},
        },
      );

      expect(updated, contains('// Top-level file banner'));
      expect(updated, contains('/* Schema reference */'));
      expect(updated, contains('// user theme comment'));
      expect(updated, contains('// Keep user custom server untouched'));
      expect(updated, contains('\r\n'));

      final decoded = McpClientConfig.decodeJsonc(updated) as Map<String, dynamic>;
      expect(decoded['theme'], 'dark');
      final mcp = decoded['mcp'] as Map<String, dynamic>;
      expect(mcp['timeout'], 5000);
      expect(mcp.containsKey('legacyOne'), isFalse);

      final servers = mcp['servers'] as Map<String, dynamic>;
      expect(servers.containsKey('stale'), isFalse);
      expect(servers['userCustom'], isNotNull);
      expect((servers['legacyOne'] as Map)['disabled'], isTrue);
      expect((servers['legacyOne'] as Map).containsKey('enabled'), isFalse);
      expect((servers['demo'] as Map)['command'], ['node', 'index.js']);
      expect(
        ((servers['hubMCP'] as Map)['headers'] as Map)['Authorization'],
        'Bearer secret-token',
      );
    });

    test('McpClientConfigurator.configure(openCode) preserves opencode.jsonc comments and writes .bak', () async {
      final temp = await Directory.systemTemp.createTemp('opencode_jsonc_bak_');
      addTearDown(() async {
        if (await temp.exists()) await temp.delete(recursive: true);
      });

      await McpPaths.withProfile(temp, () async {
        McpPaths.resetOpenCodePathCache();
        final dir = Directory(McpPaths.openCodeConfigDirectory)
          ..createSync(recursive: true);
        final jsoncFile = File(p.join(dir.path, 'opencode.jsonc'));
        const initialJsonc = '''
{
  // Keep my OpenCode comment
  "theme": "tokyo-night",
  "mcp": {
    "servers": {
      "manual": {
        "type": "local",
        "command": ["uv", "run", "manual-mcp"]
      }
    }
  }
}
''';
        await jsoncFile.writeAsString(initialJsonc);
        McpPaths.resetOpenCodePathCache();
        expect(McpPaths.openCodeMcpConfigPath, jsoncFile.path);

        const server = McpServerEntry(
          id: 'context7',
          name: 'Context7',
          transport: McpTransport.stdio,
          command: 'npx',
          args: ['-y', '@upstash/context7-mcp'],
          enabled: true,
        );

        final res = await McpClientConfigurator.configure(
          AgentPlatformId.openCode,
          servers: const [server],
        );
        expect(res.ok, isTrue, reason: res.message);
        expect(res.path, jsoncFile.path);

        final updatedText = await jsoncFile.readAsString();
        expect(updatedText, contains('// Keep my OpenCode comment'));
        expect(updatedText, contains('"manual"'));
        expect(updatedText, contains('"context7"'));

        final bakFile = File('${jsoncFile.path}.bak');
        expect(await bakFile.exists(), isTrue);
        expect(await bakFile.readAsString(), initialJsonc);
      });
    });
  });

  group('Codex TOML edge cases', () {
    test('handles indented headers, dotted nested keys, single-quote literals, ] inside args, and control escapes', () {
      const existingToml = '''
model = "gpt-5"

  [mcp_servers."a.b"]
  command = 'C:\\Users\\demo\\bin\\tool.exe'
  args = ["-c", "arr[0] = 1", "foo]bar"]
  enabled = true

    [mcp_servers."a.b".tools."bar.baz"]
    approval_mode = "auto"

  [mcp_servers.'lit.id']
  url = 'https://example.com/mcp?x=[1]'
  enabled = true
''';

      final sections = CodexMcpTomlRewriter.scanTables(existingToml);
      expect(sections.length, 3);
      expect(sections[0].serverId, 'a.b');
      expect(sections[0].suffixSegments, isEmpty);
      expect(sections[1].serverId, 'a.b');
      expect(sections[1].suffixSegments, ['tools', 'bar.baz']);
      expect(sections[2].serverId, 'lit.id');
      expect(sections[2].suffixSegments, isEmpty);

      final parsedAb = McpClientConfig.readCodexServerTable(existingToml, 'a.b');
      expect(parsedAb, isNotNull);
      expect(parsedAb!.command, r'C:\Users\demo\bin\tool.exe');
      expect(parsedAb.args, ['-c', 'arr[0] = 1', 'foo]bar']);
      expect(parsedAb.enabled, isTrue);

      final parsedLit = McpClientConfig.readCodexServerTable(
        existingToml,
        'lit.id',
      );
      expect(parsedLit, isNotNull);
      expect(parsedLit!.url, 'https://example.com/mcp?x=[1]');

      // Control character escaping/unescaping round-trip and multiline literal/basic strings.
      const controlRaw = 'line1\n\t\b\f\r"quote"\\slash\x01\x1F\x7F';
      final escaped = CodexMcpTomlRewriter.escapeTomlString(controlRaw);
      expect(escaped, isNot(contains('\n')));
      expect(escaped, isNot(contains('\x01')));
      expect(escaped, contains(r'\b'));
      expect(escaped, contains(r'\f'));
      expect(escaped, contains(r'\u0001'));
      expect(escaped, contains(r'\u001F'));
      expect(escaped, contains(r'\u007F'));
      expect(CodexMcpTomlRewriter.unescapeTomlString(escaped), controlRaw);

      final serverWithEdgeCases = McpServerEntry(
        id: 'a.b',
        name: 'Dotted Server',
        transport: McpTransport.stdio,
        command: r'C:\tools\run.exe',
        args: const ['-c', 'payload[0]', 'line1\nline2\x07'],
        env: const {'SECRET.KEY': 'val\twith\ncontrols'},
        cwd: r'C:\work\dir',
        enabled: true,
      );

      final rewritten = McpClientConfig.upsertCodexToml(
        existingToml,
        servers: [serverWithEdgeCases],
        managedIds: const {'a.b'},
        removeIds: const {'lit.id'},
      );

      expect(rewritten, contains('[mcp_servers."a.b"]'));
      expect(rewritten, contains('[mcp_servers."a.b".tools."bar.baz"]'));
      expect(rewritten, contains('approval_mode = "auto"'));
      expect(rewritten, isNot(contains('lit.id')));

      final diag = McpClientConfig.diagnoseCodexServer(
        rewritten,
        server: serverWithEdgeCases,
      );
      expect(diag.isAligned, isTrue, reason: 'diffs=${diag.diffs}');
    });

    test('parseTableEntries handles dotted inline keys, multiline arrays, and ignores ] inside strings', () {
      const body = '''
command = 'C:\\raw\\no-escape\\server.exe'
args = [
  "first[0]",
  'second]value',
  """multi
line[arg]"""
]
http_headers."X-Api-Key" = 'literal-key'
env = { "PATH.EXTRA" = "C:\\\\bin", SIMPLE = 'ok' }
enabled = false
''';
      final entries = CodexMcpTomlRewriter.parseTableEntries(body);
      expect(entries['command'], r'C:\raw\no-escape\server.exe');
      expect(entries['args'], ['first[0]', 'second]value', 'multi\nline[arg]']);
      expect(entries['enabled'], isFalse);
      final headers = entries['http_headers'] as Map<String, Object?>;
      expect(headers['X-Api-Key'], 'literal-key');
      final env = entries['env'] as Map<String, Object?>;
      expect(env['PATH.EXTRA'], r'C:\bin');
      expect(env['SIMPLE'], 'ok');
    });
  });

  group('Atomic writes (ResilientFileOps) & WritableTemp', () {
    test('writeStringAtomic and writeBytesAtomic leave no .tmp/.old residue and preserve .bak when requested', () async {
      final temp = await Directory.systemTemp.createTemp('atomic_write_probe_');
      addTearDown(() async {
        if (await temp.exists()) await temp.delete(recursive: true);
      });

      final target = File(p.join(temp.path, 'nested', 'config.json'));
      await ResilientFileOps.writeStringAtomic(target, '{"v":1}');
      expect(await target.readAsString(), '{"v":1}');
      expect(File('${target.path}.bak').existsSync(), isFalse);

      await ResilientFileOps.writeStringAtomic(
        target,
        '{"v":2}',
        keepBackup: true,
      );
      expect(await target.readAsString(), '{"v":2}');
      expect(await File('${target.path}.bak').readAsString(), '{"v":1}');

      final bytes = Uint8List.fromList([1, 2, 3, 4]);
      await ResilientFileOps.writeBytesAtomic(target, bytes);
      expect(await target.readAsBytes(), bytes);

      final leftovers = target.parent.listSync().where((e) {
        final name = p.basename(e.path);
        return name.endsWith('.tmp') || name.endsWith('.old');
      });
      expect(leftovers, isEmpty);
    });

    test('assertNoSymlinkBetween blocks escaping root and symlinked targets', () async {
      final temp = await Directory.systemTemp.createTemp('symlink_probe_');
      addTearDown(() async {
        if (await temp.exists()) await temp.delete(recursive: true);
      });

      final root = Directory(p.join(temp.path, 'root'))..createSync();
      final outside = Directory(p.join(temp.path, 'outside'))..createSync();
      final safeTarget = p.join(root.path, 'sub', 'file.txt');

      await ResilientFileOps.assertNoSymlinkBetween(
        rootDir: root.path,
        targetPath: safeTarget,
      );
      ResilientFileOps.assertNoSymlinkBetweenSync(
        rootDir: root.path,
        targetPath: safeTarget,
      );

      await expectLater(
        ResilientFileOps.assertNoSymlinkBetween(
          rootDir: root.path,
          targetPath: p.join(outside.path, 'escape.txt'),
        ),
        throwsFormatException,
      );
      expect(
        () => ResilientFileOps.assertNoSymlinkBetweenSync(
          rootDir: root.path,
          targetPath: p.join(outside.path, 'escape.txt'),
        ),
        throwsFormatException,
      );

      final linkPath = p.join(root.path, 'linked_dir');
      var linkCreated = false;
      try {
        Link(linkPath).createSync(outside.path);
        linkCreated = true;
      } on FileSystemException {
        linkCreated = false;
      }
      if (linkCreated) {
        await expectLater(
          ResilientFileOps.assertNoSymlinkBetween(
            rootDir: root.path,
            targetPath: p.join(linkPath, 'secret.txt'),
          ),
          throwsFormatException,
        );
        expect(
          () => ResilientFileOps.assertNoSymlinkBetweenSync(
            rootDir: root.path,
            targetPath: p.join(linkPath, 'secret.txt'),
          ),
          throwsFormatException,
        );
      }
    });

    test('WritableTemp creates openable files and directories without touching ~/.mcp-hub', () async {
      final candidates = WritableTemp.candidatePaths(
        systemTempPath: r'C:\NonExistent\Tmp',
        env: const {
          'TEMP': r'C:\EnvTemp',
          'USERPROFILE': r'C:\Users\Demo',
        },
        isWindows: true,
      );
      expect(candidates.first, r'C:\NonExistent\Tmp');
      expect(candidates, contains(r'C:\EnvTemp'));
      expect(candidates, contains(r'C:\Users\Demo\AppData\Local\Temp'));
      expect(candidates, contains(r'C:\Users\Demo\.mcp_hub\tmp'));

      final file = await WritableTemp.createFile('sec_probe', '.ps1');
      addTearDown(() async {
        if (await file.exists()) await file.delete();
      });
      expect(await file.exists(), isTrue);
      await ResilientFileOps.writeStringAtomic(file, 'Write-Output "ok"');
      expect(await file.readAsString(), 'Write-Output "ok"');

      final dir = await WritableTemp.createDir('sec_probe_dir');
      addTearDown(() async {
        if (await dir.exists()) await dir.delete(recursive: true);
      });
      expect(await dir.exists(), isTrue);
      expect(await WritableTemp.canUse(dir), isTrue);
    });
  });

  group('Consolidated security boundary probes', () {
    test('RepoUrlValidator, RepoName.isValidServerId, McpRepoService, WebDAV HTTP guard, and ZIP codecs hold boundaries', () async {
      expect(RepoUrlValidator.isValid('https://github.com/org/repo.git'), isTrue);
      expect(RepoUrlValidator.isValid('ssh://git@github.com/org/repo.git'), isTrue);
      expect(RepoUrlValidator.isValid('git@github.com:org/repo.git'), isTrue);
      expect(RepoUrlValidator.isValid('http://github.com/org/repo.git'), isFalse);
      expect(RepoUrlValidator.isValid('file:///etc/passwd'), isFalse);
      expect(RepoUrlValidator.isValid('ext::sh -c id'), isFalse);
      expect(RepoUrlValidator.isValid('--upload-pack=evil'), isFalse);

      expect(RepoName.isValidServerId('valid-mcp_1'), isTrue);
      expect(RepoName.isValidServerId('CON'), isFalse);
      expect(RepoName.isValidServerId('nul.json'), isFalse);
      expect(RepoName.isValidServerId('../escape'), isFalse);

      final temp = await Directory.systemTemp.createTemp('sec_boundary_probe_');
      addTearDown(() async {
        if (await temp.exists()) await temp.delete(recursive: true);
      });

      await McpPaths.withProfile(temp, () async {
        final repoRes = await McpRepoService().clone(
          id: '../evil',
          repoUrl: 'https://github.com/org/repo.git',
        );
        expect(repoRes.ok, isFalse);
        expect(Directory(McpPaths.serversRoot).existsSync(), isFalse);
      });

      const blockedHttp = WebDavConfig(
        enabled: true,
        serverUrl: 'http://192.168.1.10/dav/',
        username: 'u',
        password: 'p',
        remotePath: '/AgentHub',
        autoSync: false,
        autoPull: false,
        pollIntervalSeconds: 60,
        pushDebounceSeconds: 5,
      );
      expect(() => WebDavZipTransfer().clientFor(blockedHttp), throwsStateError);
      expect(
        WebDavZipTransfer().clientFor(
          blockedHttp.copyWith(serverUrl: 'http://127.0.0.1:8080/dav/'),
        ),
        isNotNull,
      );

      final codec = CatalogZipCodec();
      final travBytes = ZipEncoder().encodeBytes(
        Archive()..addFile(ArchiveFile.bytes('../catalog.json', utf8.encode('{}'))),
      );
      expect(() => codec.decodeBytes(travBytes), throwsFormatException);

      final zipCodec = const ZipDirectoryCodec();
      final extractDir = Directory(p.join(temp.path, 'zip_out'));
      final zipRes = await zipCodec.extractBytesWithMeta(
        zipBytes: travBytes,
        targetDir: extractDir.path,
      );
      expect(zipRes.fileCount, 0);
      expect(File(p.join(temp.path, 'catalog.json')).existsSync(), isFalse);
      final bombZipBytes = ZipEncoder().encodeBytes(
        Archive()..addFile(ArchiveFile.bytes('ok.txt', Uint8List(4096))),
      );
      await expectLater(
        zipCodec.extractBytesWithMeta(
          zipBytes: bombZipBytes,
          targetDir: extractDir.path,
          maxTotalBytes: 512,
        ),
        throwsFormatException,
      );
    });
  });
}

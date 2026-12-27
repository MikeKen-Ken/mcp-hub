import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mcp_hub/controllers/hub_controller.dart';
import 'package:mcp_hub/features/app_update/app_update_installer.dart';
import 'package:mcp_hub/features/operation_logs/operation_logs.dart';
import 'package:mcp_hub/models/mcp_server_entry.dart';
import 'package:mcp_hub/models/mcp_transport.dart';
import 'package:mcp_hub/services/mcp_catalog_store.dart';
import 'package:mcp_hub/services/mcp_client_config_reader.dart';
import 'package:mcp_hub/services/mcp_paths_io.dart';
import 'package:mcp_hub/webdav/webdav_config.dart';
import 'package:mcp_hub/webdav/zip_directory_codec.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

class _MemCatalogStore extends McpCatalogStore {
  @override
  Future<List<McpServerEntry>> load() async => const [];

  @override
  Future<void> save(List<McpServerEntry> servers) async {}
}

class _MemWebDavConfigStore extends WebDavConfigStore {
  @override
  Future<WebDavConfig> load() async => WebDavConfig.empty;

  @override
  Future<void> save(WebDavConfig config) async {}
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  test('McpClientConfigReader.parseCodexServers handles indented/single-quoted/commented headers and ignores multiline strings', () {
    const toml = '''
  [  mcp_servers."my.srv" ]
  command = 'C:\\Users\\demo\\bin\\srv.exe'
  args = ["[a]", "b]c", """
[mcp_servers.fake]
command = "bad"
"""]
  enabled = true

[mcp_servers.'lit.srv'] # trailing comment
url = 'https://example.com/mcp'
enabled = true
''';

    final parsed = McpClientConfigReader.parseCodexServers(toml);
    final byId = {for (final s in parsed) s.id: s};

    expect(byId.keys, containsAll(['my.srv', 'lit.srv']));
    expect(byId.containsKey('fake'), isFalse);
    expect(byId['my.srv']!.command, r'C:\Users\demo\bin\srv.exe');
    expect(
      byId['my.srv']!.args,
      ['[a]', 'b]c', '[mcp_servers.fake]\ncommand = "bad"\n'],
    );
    expect(byId['lit.srv']!.url, 'https://example.com/mcp');
  });

  test('HubController.addServer rejects Windows reserved device names like CON', () async {
    final temp = await Directory.systemTemp.createTemp('reg_reserved_id_');
    addTearDown(() async {
      if (await temp.exists()) await temp.delete(recursive: true);
    });

    final hub = McpPaths.withProfile(
      temp,
      () => HubController(
        catalogStore: _MemCatalogStore(),
        webDavConfigStore: _MemWebDavConfigStore(),
        operationLogStore: OperationLogStore(persistToFile: false),
        initiallyLoading: false,
      ),
    );
    addTearDown(() async {
      await hub.shutdown();
      hub.dispose();
    });

    await expectLater(
      McpPaths.withProfile(
        temp,
        () => hub.addServer(
          name: 'CON',
          transport: McpTransport.stdio,
          command: 'echo',
          enabled: false,
          cloneRepo: false,
        ),
      ),
      throwsA(anyOf(isA<FormatException>(), isA<StateError>())),
    );
  });

  test('safeZipRelativeSegments and extractors reject Windows reserved names and trailing-dot segments', () async {
    for (final unsafe in const ['CON.txt', 'NUL', 'foo.']) {
      expect(
        safeZipRelativeSegments(unsafe),
        isNull,
        reason: 'safeZipRelativeSegments should reject $unsafe',
      );
    }

    final temp = await Directory.systemTemp.createTemp('reg_zip_win_names_');
    addTearDown(() async {
      if (await temp.exists()) await temp.delete(recursive: true);
    });

    final installer = AppUpdateInstaller();
    for (final unsafe in const ['CON.txt', 'NUL', 'foo.']) {
      final zipBytes = ZipEncoder().encodeBytes(
        Archive()..addFile(ArchiveFile.bytes(unsafe, utf8.encode('payload'))),
      );
      final zipFile = File(p.join(temp.path, '${unsafe.hashCode}.zip'))
        ..writeAsBytesSync(zipBytes);
      await expectLater(
        installer.extractZip(zipFile),
        throwsFormatException,
        reason: 'AppUpdateInstaller.extractZip should reject $unsafe with FormatException',
      );
    }
  });
}

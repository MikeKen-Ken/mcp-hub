import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mcp_hub/features/antigravity_plugins/antigravity_config_sync.dart';
import 'package:mcp_hub/features/config_backup/auto_backup_settings.dart';
import 'package:mcp_hub/features/config_backup/auto_config_backup_service.dart';
import 'package:mcp_hub/features/config_backup/config_backup_manifest.dart';
import 'package:mcp_hub/features/config_backup/config_backup_paths.dart';
import 'package:mcp_hub/features/config_backup/config_backup_service.dart';
import 'package:mcp_hub/features/skill_sync/agent_resource_kind.dart';
import 'package:mcp_hub/features/skill_sync/skill_target.dart';
import 'package:mcp_hub/models/mcp_server_entry.dart';
import 'package:mcp_hub/models/mcp_transport.dart';
import 'package:mcp_hub/webdav/zip_directory_codec.dart';
import 'package:path/path.dart' as p;

void main() {
  group('AutoBackupSettings', () {
    test('默认每 10 分钟且启用，自动备份保留 14 天', () {
      const settings = AutoBackupSettings();
      expect(settings.enabled, isTrue);
      expect(settings.intervalMinutes, 10);
      expect(settings.retentionDays, 14);
      expect(settings.directory, isNull);
    });

    test('读取设置时把过短间隔和保留天数限制为 1', () {
      final settings = AutoBackupSettings.fromJson({
        'enabled': true,
        'directory': '  D:/backups  ',
        'intervalMinutes': 0,
        'retentionDays': 0,
      });
      expect(settings.enabled, isTrue);
      expect(settings.directory, 'D:/backups');
      expect(settings.intervalMinutes, 1);
      expect(settings.retentionDays, 1);
    });
  });

  group('ConfigBackupManifest', () {
    test('json roundtrip', () {
      final original = ConfigBackupManifest(
        formatVersion: ConfigBackupManifest.currentFormatVersion,
        exportedAt: DateTime.utc(2026, 8, 7, 9),
        appName: 'Agent Hub',
        fileCount: 3,
        contentFingerprint: 'abc123',
        notes: 'test',
      );
      final restored = ConfigBackupManifest.fromJson(original.toJson());
      expect(restored.formatVersion, original.formatVersion);
      expect(restored.appName, original.appName);
      expect(restored.fileCount, 3);
      expect(restored.contentFingerprint, 'abc123');
      expect(restored.notes, 'test');
      expect(restored.exportedAt.toUtc(), DateTime.utc(2026, 8, 7, 9));

      final legacy = ConfigBackupManifest.fromJson({
        'formatVersion': 1,
        'exportedAt': '2026-08-07T09:00:00Z',
        'appName': 'Agent Hub',
        'contentFingerprint': '   ',
      });
      expect(legacy.contentFingerprint, isNull);
    });
  });

  group('ConfigBackupPaths', () {
    test('zip 相对路径稳定', () {
      expect(
        ConfigBackupPaths.resourceZipDir(
          AgentResourceKind.skill,
          SkillTarget.cursor,
        ),
        'resources/skills/cursor',
      );
      expect(
        ConfigBackupPaths.resourceZipDir(
          AgentResourceKind.command,
          SkillTarget.cursor,
        ),
        'resources/commands/cursor',
      );
      expect(
        ConfigBackupPaths.codexAgentsMdZipPath,
        'resources/codex/AGENTS.md',
      );
    });
  });

  group('ConfigBackupService', () {
    test('suggestedFileName 含时间戳', () {
      final name = ConfigBackupService().suggestedFileName(
        DateTime(2026, 8, 7, 15, 2, 9),
      );
      expect(name, 'AgentHub-backup-20260807-150209.zip');
    });

    test('export/import roundtrip catalog', () async {
      final temp = await Directory.systemTemp.createTemp(
        'mcp_hub_backup_test_',
      );
      addTearDown(() async {
        if (await temp.exists()) await temp.delete(recursive: true);
      });

      final zipPath = p.join(temp.path, 'backup.zip');
      final servers = [
        const McpServerEntry(
          id: 'demo',
          name: 'Demo',
          transport: McpTransport.stdio,
          command: 'npx',
          args: ['-y', 'demo'],
          enabled: true,
        ),
      ];

      final service = ConfigBackupService(
        resourceSourcesProvider: () => const [],
        codexAgentsMdPathProvider: () => null,
        antigravityPluginsPathProvider: () => null,
        antigravityConfigLayoutProvider: () => null,
        cursorHooksLayoutProvider: () => null,
      );
      final exported = await service.exportToZip(
        zipPath: zipPath,
        servers: servers,
      );
      expect(exported.ok, isTrue, reason: exported.message);
      expect(File(zipPath).existsSync(), isTrue);

      // 校验 zip 内有 manifest
      final bytes = await File(zipPath).readAsBytes();
      expect(bytes.length, greaterThan(0));

      // 用手动解压目录结构验证 catalog 内容：通过 import 的 servers 字段
      // 注意：import 会写入真实部署路径；在 CI/无桌面路径时可能仍 ok 但 servers 可解析。
      // 这里直接读 zip 字节不够方便，改为解压后读 catalog。
      final extractDir = Directory(p.join(temp.path, 'out'));
      await extractDir.create();
      // 复用 service 私有逻辑不便；用 archive 解压在测试里直接验证建议用 export 后的 staging——
      // 简化：确认文件存在且 message 含 MCP 数量。
      expect(exported.serverCount, 1);
      expect(exported.message, contains('1 个 MCP'));

      // 再验证 catalog.json 可被 Json 解析：用 ZipDecoder
      final archive = ZipDecoder().decodeBytes(bytes);
      final catalogEntry = archive.findFile('catalog.json');
      expect(catalogEntry, isNotNull);
      final catalogJson =
          jsonDecode(utf8.decode(catalogEntry!.content as List<int>))
              as Map<String, dynamic>;
      expect((catalogJson['servers'] as List).length, 1);
      expect((catalogJson['servers'] as List).first['id'], 'demo');

      final manifestEntry = archive.findFile('manifest.json');
      expect(manifestEntry, isNotNull);
    });

    test('内容指纹覆盖 MCP、资源文件和 AGENTS.md，且不含原文', () async {
      final temp = await Directory.systemTemp.createTemp('backup_hash_test_');
      addTearDown(() async {
        if (await temp.exists()) await temp.delete(recursive: true);
      });
      final resources = Directory(p.join(temp.path, 'skills'));
      await resources.create();
      final skill = File(p.join(resources.path, 'example.md'));
      await skill.writeAsString('first');
      final agents = File(p.join(temp.path, 'AGENTS.md'));
      await agents.writeAsString('agent first');
      final service = ConfigBackupService(
        resourceSourcesProvider: () => [
          ConfigBackupResourceSource(
            sourcePath: resources.path,
            zipPath: 'resources/skills/antigravity',
          ),
        ],
        codexAgentsMdPathProvider: () => agents.path,
        antigravityPluginsPathProvider: () => null,
        antigravityConfigLayoutProvider: () => null,
        cursorHooksLayoutProvider: () => null,
      );
      const servers = [
        McpServerEntry(id: 'demo', name: 'Demo', transport: McpTransport.stdio),
      ];

      final original = await service.contentFingerprint(servers: servers);
      expect(await service.contentFingerprint(servers: servers), original);
      expect(original, isNot(contains('first')));

      await skill.writeAsString('changed');
      expect(
        await service.contentFingerprint(servers: servers),
        isNot(original),
      );

      await skill.writeAsString('first');
      await agents.writeAsString('agent changed');
      expect(
        await service.contentFingerprint(servers: servers),
        isNot(original),
      );

      await agents.writeAsString('agent first');
      const changedServers = [
        McpServerEntry(
          id: 'demo',
          name: 'Changed',
          transport: McpTransport.stdio,
        ),
      ];
      expect(
        await service.contentFingerprint(servers: changedServers),
        isNot(original),
      );
    });

    test('备份导出/指纹/恢复包含过滤后的 Antigravity 插件与配置', () async {
      final temp = await Directory.systemTemp.createTemp('backup_agy_cfg_');
      addTearDown(() async {
        if (await temp.exists()) await temp.delete(recursive: true);
      });

      AntigravityConfigLayout makeConfigLayout(String rootName) {
        final home = p.join(temp.path, rootName);
        return AntigravityConfigLayout(
          homeDir: home,
          configJsonPath: p.join(home, 'config', 'config.json'),
          sidecarsDir: p.join(home, 'config', 'sidecars'),
          pluginDataDir: p.join(home, 'antigravity', 'plugin_data'),
        );
      }

      final srcPlugins = Directory(p.join(temp.path, 'src_plugins'))
        ..createSync();
      final srcCfg = makeConfigLayout('src_home');
      File(srcCfg.configJsonPath)
        ..parent.createSync(recursive: true)
        ..writeAsStringSync(
          jsonEncode({
            'plugins': {'bat-runner': {'enabled': true}},
            'userSettings': {'remoteControlHostname': 'host-src'},
          }),
        );
      final settingFile = File(
        p.join(srcCfg.pluginDataDir, 'agy-powertools', 'settings.json'),
      );
      settingFile.parent.createSync(recursive: true);
      settingFile.writeAsStringSync('{"v":1}');
      final binaryFile = File(
        p.join(srcCfg.pluginDataDir, 'gdocs', 'bin', 'gdocs.exe'),
      );
      binaryFile.parent.createSync(recursive: true);
      binaryFile.writeAsStringSync('exe-src');

      final exporter = ConfigBackupService(
        resourceSourcesProvider: () => const [],
        codexAgentsMdPathProvider: () => null,
        cursorHooksLayoutProvider: () => null,
        antigravityPluginsPathProvider: () => srcPlugins.path,
        antigravityConfigLayoutProvider: () => srcCfg,
      );

      final fp1 = await exporter.contentFingerprint(servers: const []);
      settingFile.writeAsStringSync('{"v":2}');
      final fp2 = await exporter.contentFingerprint(servers: const []);
      expect(fp2, isNot(fp1));

      final zipPath = p.join(temp.path, 'agy_backup.zip');
      final exported = await exporter.exportToZip(
        zipPath: zipPath,
        servers: const [],
        contentFingerprint: fp2,
      );
      expect(exported.ok, isTrue, reason: exported.message);
      expect(await exporter.readManifestFingerprint(zipPath), fp2);

      final archive = ZipDecoder().decodeBytes(File(zipPath).readAsBytesSync());
      expect(
        archive.findFile(
          '${ConfigBackupPaths.antigravityPluginsZipDir}/.antigravity-config/config.json',
        ),
        isNotNull,
      );
      expect(
        archive.findFile(
          '${ConfigBackupPaths.antigravityPluginsZipDir}/.antigravity-config/plugin_data/agy-powertools/settings.json',
        ),
        isNotNull,
      );
      expect(
        archive.findFile(
          '${ConfigBackupPaths.antigravityPluginsZipDir}/.antigravity-config/plugin_data/gdocs/bin/gdocs.exe',
        ),
        isNull,
      );

      final dstPlugins = Directory(p.join(temp.path, 'dst_plugins'))
        ..createSync();
      final dstCfg = makeConfigLayout('dst_home');
      File(dstCfg.configJsonPath)
        ..parent.createSync(recursive: true)
        ..writeAsStringSync(
          jsonEncode({'userSettings': {'remoteControlHostname': 'host-dst'}}),
        );
      final dstBinary = File(
        p.join(dstCfg.pluginDataDir, 'gdocs', 'bin', 'gdocs.exe'),
      );
      dstBinary.parent.createSync(recursive: true);
      dstBinary.writeAsStringSync('keep-dst-exe');

      final importer = ConfigBackupService(
        resourceSourcesProvider: () => const [],
        codexAgentsMdPathProvider: () => null,
        cursorHooksLayoutProvider: () => null,
        antigravityPluginsPathProvider: () => dstPlugins.path,
        antigravityConfigLayoutProvider: () => dstCfg,
      );
      final imported = await importer.importFromZip(zipPath);
      expect(imported.result.ok, isTrue, reason: imported.result.message);

      final restoredConfig =
          jsonDecode(File(dstCfg.configJsonPath).readAsStringSync())
              as Map<String, dynamic>;
      expect(
        (restoredConfig['userSettings'] as Map)['remoteControlHostname'],
        'host-dst',
      );
      expect(
        (restoredConfig['plugins'] as Map)['bat-runner'],
        {'enabled': true},
      );
      expect(
        File(
          p.join(dstCfg.pluginDataDir, 'agy-powertools', 'settings.json'),
        ).readAsStringSync(),
        '{"v":2}',
      );
      expect(dstBinary.readAsStringSync(), 'keep-dst-exe');
    });

    test('内容指纹忽略插件运行态噪音文件，但保留用户 state.json 变更', () async {
      final temp = await Directory.systemTemp.createTemp('backup_noise_test_');
      addTearDown(() async {
        if (await temp.exists()) await temp.delete(recursive: true);
      });

      final home = p.join(temp.path, 'home');
      final cfgLayout = AntigravityConfigLayout(
        homeDir: home,
        configJsonPath: p.join(home, 'config', 'config.json'),
        sidecarsDir: p.join(home, 'config', 'sidecars'),
        pluginDataDir: p.join(home, 'antigravity', 'plugin_data'),
      );
      final pluginsDir = Directory(p.join(temp.path, 'plugins'))..createSync();

      File(cfgLayout.configJsonPath)
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('{"plugins":{}}');
      final batState = File(
        p.join(cfgLayout.pluginDataDir, 'bat-runner', 'state.json'),
      )..parent.createSync(recursive: true)
        ..writeAsStringSync('{"favorites":{"a":true}}');
      final tweaksState = File(
        p.join(cfgLayout.pluginDataDir, 'agy-client-tweaks', 'state.json'),
      )..parent.createSync(recursive: true)
        ..writeAsStringSync('{"muted":false}');

      final service = ConfigBackupService(
        resourceSourcesProvider: () => const [],
        codexAgentsMdPathProvider: () => null,
        cursorHooksLayoutProvider: () => null,
        antigravityPluginsPathProvider: () => pluginsDir.path,
        antigravityConfigLayoutProvider: () => cfgLayout,
      );

      final baseline = await service.contentFingerprint(servers: const []);

      // 写入各类运行时噪音文件与目录，指纹必须保持不变
      File(p.join(cfgLayout.pluginDataDir, 'agy-powertools', 'quota-snapshots.json'))
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('{"q":1}');
      File(p.join(cfgLayout.pluginDataDir, 'agy-client-tweaks', 'inspector-snapshots.json'))
          .writeAsStringSync('{"snap":1}');
      File(p.join(cfgLayout.pluginDataDir, 'bat-runner', 'debug-calls.jsonl'))
          .writeAsStringSync('{"call":1}\n');
      File(p.join(cfgLayout.pluginDataDir, 'agy-powertools', 'update-state.json'))
          .writeAsStringSync('{"status":"idle"}');
      File(p.join(cfgLayout.pluginDataDir, 'agy-powertools', 'device.json'))
          .writeAsStringSync('{"deviceId":"d1"}');
      File(p.join(cfgLayout.pluginDataDir, 'agy-powertools', 'staging', 'tmp.mjs'))
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('console.log(1);');
      File(p.join(cfgLayout.pluginDataDir, 'agy-powertools', 'jobs', 'j1', 'plan.json'))
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('{}');

      expect(
        await service.contentFingerprint(servers: const []),
        baseline,
      );

      // 修改真实用户配置 state.json，指纹必须改变
      batState.writeAsStringSync('{"favorites":{"a":true,"b":true}}');
      final afterBatEdit = await service.contentFingerprint(servers: const []);
      expect(afterBatEdit, isNot(baseline));

      tweaksState.writeAsStringSync('{"muted":true}');
      expect(
        await service.contentFingerprint(servers: const []),
        isNot(afterBatEdit),
      );
    });

    test('P0-06 旧版 resources/rules/codex/AGENTS.md 恢复到注入路径且不崩溃', () async {
      final temp = await Directory.systemTemp.createTemp('legacy_codex_rule_');
      addTearDown(() async {
        if (await temp.exists()) await temp.delete(recursive: true);
      });
      final targetAgents = File(p.join(temp.path, 'codex_home', 'AGENTS.md'))
        ..createSync(recursive: true)
        ..writeAsStringSync('old-agents');
      final zipFile = File(p.join(temp.path, 'legacy.zip'));
      final archive = Archive()
        ..addFile(
          ArchiveFile.string(
            'manifest.json',
            jsonEncode({
              'formatVersion': 1,
              'exportedAt': '2026-08-01T00:00:00Z',
              'appName': 'Agent Hub',
            }),
          ),
        )
        ..addFile(
          ArchiveFile.string(
            'resources/rules/codex/AGENTS.md',
            '# Restored Codex AGENTS\n',
          ),
        );
      await zipFile.writeAsBytes(ZipEncoder().encodeBytes(archive));

      final importer = ConfigBackupService(
        resourceSourcesProvider: () => const [],
        codexAgentsMdPathProvider: () => targetAgents.path,
        antigravityPluginsPathProvider: () => null,
        antigravityConfigLayoutProvider: () => null,
        cursorHooksLayoutProvider: () => null,
      );
      final res = await importer.importFromZip(zipFile.path);
      expect(res.result.ok, isTrue, reason: res.result.message);
      expect(
        await targetAgents.readAsString(),
        '# Restored Codex AGENTS\n',
      );
    });
  });

  group('AutoConfigBackupService', () {
    test('自动备份使用指定目录和当前 MCP 清单', () async {
      final temp = await Directory.systemTemp.createTemp('auto_backup_test_');
      addTearDown(() async {
        if (await temp.exists()) await temp.delete(recursive: true);
      });
      final fake = _FakeConfigBackupService();
      final service = AutoConfigBackupService(
        backupService: fake,
        settingsStore: _MemoryAutoBackupSettingsStore(),
        defaultDirectory: temp.path,
        now: () => DateTime(2026, 8, 9, 12, 30),
        loadServers: () async => const [
          McpServerEntry(
            id: 'demo',
            name: 'Demo',
            transport: McpTransport.stdio,
          ),
        ],
      );
      addTearDown(service.dispose);

      await service.initialize();
      final result = await service.backupNow();

      expect(result.ok, isTrue);
      expect(fake.lastServers.single.id, 'demo');
      expect(
        p.basename(fake.lastPath!),
        'AgentHub-auto-backup-20260809-123000.zip',
      );
      expect(service.lastBackupPath, fake.lastPath);
      expect(service.status, AutoBackupStatus.success);
    });

    test('定时备份只在内容变化时导出，立即备份始终导出', () async {
      final temp = await Directory.systemTemp.createTemp('auto_changed_test_');
      addTearDown(() async {
        if (await temp.exists()) await temp.delete(recursive: true);
      });
      var serverName = 'Demo';
      var tick = 0;
      final fake = _FakeConfigBackupService();
      final service = AutoConfigBackupService(
        backupService: fake,
        settingsStore: _MemoryAutoBackupSettingsStore(),
        defaultDirectory: temp.path,
        now: () => DateTime(2026, 8, 9, 12, tick++),
        loadServers: () async => [
          McpServerEntry(
            id: 'demo',
            name: serverName,
            transport: McpTransport.stdio,
          ),
        ],
      );
      addTearDown(service.dispose);

      await service.initialize();
      // 空目录首次检查应生成基线备份
      final initial = await service.backupIfChanged();
      expect(initial.ok, isTrue);
      expect(fake.exportCalls, 1);
      expect(service.lastCheckSkipped, isFalse);
      expect(service.status, AutoBackupStatus.success);

      // 无变更再次检查应跳过
      final skipped = await service.backupIfChanged();
      expect(skipped.ok, isTrue);
      expect(skipped.message, '配置未变化，已跳过自动备份');
      expect(fake.exportCalls, 1);
      expect(service.lastCheckSkipped, isTrue);
      expect(service.lastCheckAt, isNotNull);
      expect(service.status, AutoBackupStatus.skipped);

      // 修改配置后触发新备份
      serverName = 'Changed';
      expect((await service.backupIfChanged()).ok, isTrue);
      expect(fake.exportCalls, 2);
      expect(service.lastCheckSkipped, isFalse);
      expect(service.status, AutoBackupStatus.success);

      // 立即备份始终导出
      expect((await service.backupNow()).ok, isTrue);
      expect(fake.exportCalls, 3);
    });

    test('重启后复用上次备份指纹：未改动跳过，重启前离线改动不漏备', () async {
      final temp = await Directory.systemTemp.createTemp('auto_restart_test_');
      addTearDown(() async {
        if (await temp.exists()) await temp.delete(recursive: true);
      });
      var serverName = 'Demo';
      var tick = 0;
      final store = _MemoryAutoBackupSettingsStore();
      final fake = _FakeConfigBackupService();

      AutoConfigBackupService createService() => AutoConfigBackupService(
        backupService: fake,
        settingsStore: store,
        defaultDirectory: temp.path,
        now: () => DateTime(2026, 8, 9, 12, tick++),
        loadServers: () async => [
          McpServerEntry(
            id: 'demo',
            name: serverName,
            transport: McpTransport.stdio,
          ),
        ],
      );

      final first = createService();
      await first.initialize();
      expect((await first.backupIfChanged()).ok, isTrue);
      expect(fake.exportCalls, 1);
      first.dispose();

      // 重启后未修改配置 -> 跳过
      final second = createService();
      await second.initialize();
      final skipped = await second.backupIfChanged();
      expect(skipped.message, '配置未变化，已跳过自动备份');
      expect(fake.exportCalls, 1);
      expect(second.lastCheckSkipped, isTrue);
      second.dispose();

      // 重启前离线改了配置 -> 必须检测到并备份
      serverName = 'EditedOffline';
      final third = createService();
      await third.initialize();
      expect((await third.backupIfChanged()).ok, isTrue);
      expect(fake.exportCalls, 2);
      expect(third.lastCheckSkipped, isFalse);
      third.dispose();
    });

    test('目录中出现外部同步的新备份包时对齐指纹并跳过重复备份', () async {
      final temp = await Directory.systemTemp.createTemp('auto_external_zip_');
      addTearDown(() async {
        if (await temp.exists()) await temp.delete(recursive: true);
      });
      const servers = [
        McpServerEntry(id: 'demo', name: 'Demo', transport: McpTransport.stdio),
      ];
      final realService = ConfigBackupService(
        resourceSourcesProvider: () => const [],
        codexAgentsMdPathProvider: () => null,
        antigravityPluginsPathProvider: () => null,
        antigravityConfigLayoutProvider: () => null,
        cursorHooksLayoutProvider: () => null,
      );
      final fp = await realService.contentFingerprint(servers: servers);
      final syncedZip = p.join(
        temp.path,
        'AgentHub-auto-backup-20260809-120000.zip',
      );
      await realService.exportToZip(
        zipPath: syncedZip,
        servers: servers,
        contentFingerprint: fp,
      );

      final autoService = AutoConfigBackupService(
        backupService: realService,
        settingsStore: _MemoryAutoBackupSettingsStore(),
        defaultDirectory: temp.path,
        now: () => DateTime(2026, 8, 9, 12, 10),
        loadServers: () async => servers,
      );
      addTearDown(autoService.dispose);
      await autoService.initialize();

      final result = await autoService.backupIfChanged();
      expect(result.ok, isTrue);
      expect(result.message, '配置未变化，已跳过自动备份');
      expect(autoService.lastCheckSkipped, isTrue);
      final zips = Directory(temp.path)
          .listSync()
          .whereType<File>()
          .where((f) => f.path.endsWith('.zip'))
          .toList();
      expect(zips.length, 1);
    });

    test('切换到新的空备份目录时重置基线并生成新目录首份备份', () async {
      final temp = await Directory.systemTemp.createTemp('auto_switch_dir_');
      addTearDown(() async {
        if (await temp.exists()) await temp.delete(recursive: true);
      });
      final dirA = Directory(p.join(temp.path, 'a'))..createSync();
      final dirB = Directory(p.join(temp.path, 'b'))..createSync();
      var tick = 0;
      final fake = _FakeConfigBackupService();
      final service = AutoConfigBackupService(
        backupService: fake,
        settingsStore: _MemoryAutoBackupSettingsStore(),
        defaultDirectory: dirA.path,
        now: () => DateTime(2026, 8, 9, 12, tick++),
        loadServers: () async => const [
          McpServerEntry(id: 'demo', name: 'Demo', transport: McpTransport.stdio),
        ],
      );
      addTearDown(service.dispose);
      await service.initialize();

      expect((await service.backupIfChanged()).ok, isTrue);
      expect(fake.exportCalls, 1);

      await service.updateSettings(
        service.settings.copyWith(directory: dirB.path),
      );
      expect((await service.backupIfChanged()).ok, isTrue);
      expect(fake.exportCalls, 2);
      expect(p.dirname(fake.lastPath!), dirB.path);
    });

    test('只清理超过保留天数的自动备份', () async {
      final temp = await Directory.systemTemp.createTemp('auto_cleanup_test_');
      addTearDown(() async {
        if (await temp.exists()) await temp.delete(recursive: true);
      });
      final oldAuto = File(
        p.join(temp.path, 'AgentHub-auto-backup-20260801-000000.zip'),
      );
      final recentAuto = File(
        p.join(temp.path, 'AgentHub-auto-backup-20260810-000000.zip'),
      );
      final manual = File(p.join(temp.path, 'AgentHub-backup-manual.zip'));
      for (final file in [oldAuto, recentAuto, manual]) {
        await file.writeAsString('test');
      }
      await oldAuto.setLastModified(DateTime(2026, 8, 1));
      await recentAuto.setLastModified(DateTime(2026, 8, 10));
      await manual.setLastModified(DateTime(2026, 8, 1));

      final service = AutoConfigBackupService(
        loadServers: () async => const [],
        settingsStore: _MemoryAutoBackupSettingsStore(),
        defaultDirectory: temp.path,
        now: () => DateTime(2026, 8, 20),
      );
      addTearDown(service.dispose);
      await service.initialize();

      final result = await service.cleanupNow();

      expect(result.ok, isTrue);
      expect(result.fileCount, 1);
      expect(result.message, contains('当前目录'));
      expect(await oldAuto.exists(), isFalse);
      expect(await recentAuto.exists(), isTrue);
      expect(await manual.exists(), isTrue);
    });

    test('清理过期备份使用当前设置的保留天数', () async {
      final temp = await Directory.systemTemp.createTemp(
        'auto_cleanup_custom_test_',
      );
      addTearDown(() async {
        if (await temp.exists()) await temp.delete(recursive: true);
      });
      final threeDaysOld = File(
        p.join(temp.path, 'AgentHub-auto-backup-20260806-000000.zip'),
      );
      await threeDaysOld.writeAsString('test');
      await threeDaysOld.setLastModified(DateTime(2026, 8, 6));

      final store = _MemoryAutoBackupSettingsStore()
        ..value = const AutoBackupSettings(retentionDays: 2);
      final service = AutoConfigBackupService(
        loadServers: () async => const [],
        settingsStore: store,
        defaultDirectory: temp.path,
        now: () => DateTime(2026, 8, 9),
      );
      addTearDown(service.dispose);
      await service.initialize();

      expect(await service.cleanupExpiredBackups(temp.path), 1);
      expect(await threeDaysOld.exists(), isFalse);
    });
  });
}

class _FakeConfigBackupService extends ConfigBackupService {
  _FakeConfigBackupService()
    : super(
        resourceSourcesProvider: () => const [],
        codexAgentsMdPathProvider: () => null,
        antigravityPluginsPathProvider: () => null,
        antigravityConfigLayoutProvider: () => null,
        cursorHooksLayoutProvider: () => null,
      );

  String? lastPath;
  List<McpServerEntry> lastServers = const [];
  String? lastContentFingerprint;
  int exportCalls = 0;
  final Map<String, String?> _fingerprintsByPath = {};

  @override
  Future<ConfigBackupResult> exportToZip({
    required String zipPath,
    required List<McpServerEntry> servers,
    String? contentFingerprint,
    List<ZipSourceEntry>? precollectedEntries,
    bool maskServerEnvSecrets = false,
  }) async {
    exportCalls += 1;
    lastPath = zipPath;
    lastServers = servers;
    lastContentFingerprint = contentFingerprint;
    _fingerprintsByPath[zipPath] = contentFingerprint;
    await File(zipPath).writeAsString('backup');
    return ConfigBackupResult(
      ok: true,
      message: '自动备份完成',
      path: zipPath,
      serverCount: servers.length,
    );
  }

  @override
  Future<String?> readManifestFingerprint(String zipPath) async {
    if (_fingerprintsByPath.containsKey(zipPath)) {
      return _fingerprintsByPath[zipPath];
    }
    return super.readManifestFingerprint(zipPath);
  }
}

class _MemoryAutoBackupSettingsStore extends AutoBackupSettingsStore {
  AutoBackupSettings value = const AutoBackupSettings();
  AutoBackupState stateValue = const AutoBackupState();

  @override
  Future<AutoBackupSettings> load() async => value;

  @override
  Future<void> save(AutoBackupSettings settings) async {
    value = settings;
  }

  @override
  Future<AutoBackupState> loadState() async => stateValue;

  @override
  Future<void> saveState(AutoBackupState state) async {
    stateValue = state;
  }
}

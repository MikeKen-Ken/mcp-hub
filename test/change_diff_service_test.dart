import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mcp_hub/features/antigravity_plugins/antigravity_config_sync.dart';
import 'package:mcp_hub/features/change_diff/change_diff.dart';
import 'package:mcp_hub/features/config_backup/config_backup.dart';
import 'package:mcp_hub/features/skill_sync/agent_resource_kind.dart';
import 'package:mcp_hub/features/skill_sync/cursor_hooks_bundle.dart';
import 'package:mcp_hub/features/skill_sync/skill_target.dart';
import 'package:mcp_hub/models/mcp_server_entry.dart';
import 'package:mcp_hub/models/mcp_transport.dart';
import 'package:path/path.dart' as p;

void main() {
  late Directory tempRoot;
  late Directory liveAgyHomeDir;
  late Directory liveAgyConfigDir;
  late Directory cacheAgyDir;
  late Directory liveAgyPluginsDir;
  late Directory cacheAgyPluginsDir;
  late Directory backupDir;
  late File baselineZip;
  late File codexAgentsFile;
  late List<McpServerEntry> servers;

  String liveResourcePath(AgentResourceKind r, SkillTarget t) => switch (r) {
    AgentResourceKind.rule => p.join(liveAgyHomeDir.path, 'GEMINI.md'),
    AgentResourceKind.skill => p.join(liveAgyConfigDir.path, 'skills'),
    AgentResourceKind.hook => p.join(liveAgyConfigDir.path, 'hooks'),
    AgentResourceKind.command => p.join(liveAgyConfigDir.path, 'commands'),
  };

  String cacheResourceDir(AgentResourceKind r, SkillTarget t) =>
      p.join(cacheAgyDir.path, r.wireName);

  AntigravityConfigLayout agyLayout() => AntigravityConfigLayout(
    homeDir: liveAgyHomeDir.path,
    configJsonPath: p.join(liveAgyConfigDir.path, 'config.json'),
    sidecarsDir: p.join(liveAgyConfigDir.path, 'sidecars'),
    pluginDataDir: p.join(
      liveAgyHomeDir.path,
      'antigravity',
      'plugin_data',
    ),
  );

  ConfigBackupService createBackupService() => ConfigBackupService(
    resourceSourcesProvider: () sync* {
      for (final r in [
        AgentResourceKind.skill,
        AgentResourceKind.rule,
      ]) {
        yield ConfigBackupResourceSource(
          sourcePath: liveResourcePath(r, SkillTarget.antigravity),
          zipPath: ConfigBackupPaths.resourceZipDir(
            r,
            SkillTarget.antigravity,
          ),
        );
      }
    },
    codexAgentsMdPathProvider: () => codexAgentsFile.path,
    antigravityPluginsPathProvider: () => liveAgyPluginsDir.path,
    antigravityConfigLayoutProvider: agyLayout,
    cursorHooksLayoutProvider: () =>
        CursorHooksLayout(configDirectory: liveAgyConfigDir.path),
  );

  ChangeDiffService createDiffService(ConfigBackupService backupService) =>
      ChangeDiffService(
        loadServers: () async => servers,
        backupService: backupService,
        backupDirectoryProvider: () => backupDir.path,
        baselineZipPathProvider: () => baselineZip.path,
        liveResourcePathProvider: liveResourcePath,
        cacheResourcePathProvider: cacheResourceDir,
        cursorHooksLayoutProvider: () =>
            CursorHooksLayout(configDirectory: liveAgyConfigDir.path),
        codexAgentsMdPathProvider: () => codexAgentsFile.path,
        antigravityPluginsPathProvider: () => liveAgyPluginsDir.path,
        antigravityPluginsCachePathProvider: () => cacheAgyPluginsDir.path,
        antigravityConfigLayoutProvider: agyLayout,
      );

  setUp(() async {
    tempRoot = await Directory.systemTemp.createTemp('mcp_hub_change_diff_');
    liveAgyHomeDir = await Directory(
      p.join(tempRoot.path, 'live_agy_home'),
    ).create(recursive: true);
    liveAgyConfigDir = await Directory(
      p.join(liveAgyHomeDir.path, 'config'),
    ).create(recursive: true);
    cacheAgyDir = await Directory(
      p.join(tempRoot.path, 'cache_agy'),
    ).create(recursive: true);
    liveAgyPluginsDir = await Directory(
      p.join(liveAgyConfigDir.path, 'plugins'),
    ).create(recursive: true);
    cacheAgyPluginsDir = await Directory(
      p.join(tempRoot.path, 'cache_agy_plugins'),
    ).create(recursive: true);
    backupDir = await Directory(
      p.join(tempRoot.path, 'backups'),
    ).create(recursive: true);
    baselineZip = File(
      p.join(tempRoot.path, 'snapshots', 'last_sync_baseline.zip'),
    );
    codexAgentsFile = File(p.join(tempRoot.path, 'codex', 'AGENTS.md'));
    await codexAgentsFile.parent.create(recursive: true);
    await codexAgentsFile.writeAsString('# Codex Baseline\n');

    servers = [
      const McpServerEntry(
        id: 'demo-mcp',
        name: 'Demo MCP',
        transport: McpTransport.stdio,
        command: 'npx',
        args: ['-y', 'demo'],
        env: {'API_TOKEN': 'secret-123'},
      ),
    ];

    final skillFile = File(
      p.join(
        liveResourcePath(AgentResourceKind.skill, SkillTarget.antigravity),
        's1',
        'SKILL.md',
      ),
    );
    await skillFile.parent.create(recursive: true);
    await skillFile.writeAsString('line1\nline2\nline3\n');

    final hookJson = File(p.join(liveAgyConfigDir.path, 'hooks.json'));
    await hookJson.writeAsString('{"hooks":[]}\n');

    final agyCfg = File(agyLayout().configJsonPath);
    await agyCfg.parent.create(recursive: true);
    await agyCfg.writeAsString(
      '{"userSettings":{"theme":"dark","remoteControlHostname":"PC-A"}}',
    );
  });

  tearDown(() async {
    if (await tempRoot.exists()) {
      await tempRoot.delete(recursive: true);
    }
  });

  test('captureSyncBaseline then no edits reports zero changes', () async {
    final backupService = createBackupService();
    final diffService = createDiffService(backupService);

    final beforeBaseline = await diffService.computeUncommittedDiff();
    expect(beforeBaseline.hasBaseline, isFalse);

    final cap = await diffService.captureSyncBaseline();
    expect(cap.ok, isTrue);

    final afterBaseline = await diffService.computeUncommittedDiff();
    expect(afterBaseline.hasBaseline, isTrue);
    expect(afterBaseline.hasChanges, isFalse);
    expect(diffService.uncommittedChangeCount, 0);
  });

  test('detects added, modified, deleted files and catalog changes vs baseline', () async {
    final backupService = createBackupService();
    final diffService = createDiffService(backupService);
    await diffService.captureSyncBaseline();

    // Modify Skill
    final skillFile = File(
      p.join(
        liveResourcePath(AgentResourceKind.skill, SkillTarget.antigravity),
        's1',
        'SKILL.md',
      ),
    );
    await skillFile.writeAsString('line1\nline2 modified\nline3\nline4\n');

    // Add Antigravity GEMINI.md Rule (single file)
    final geminiMd = File(
      liveResourcePath(AgentResourceKind.rule, SkillTarget.antigravity),
    );
    await geminiMd.writeAsString('always follow rule\n');

    // Delete Hook
    final hookJson = File(p.join(liveAgyConfigDir.path, 'hooks.json'));
    await hookJson.delete();

    // Modify Catalog
    servers = [
      servers.first.copyWith(args: ['-y', 'demo', '--v2']),
    ];

    // Change only remoteControlHostname in Antigravity config.json -> should NOT diff!
    await File(agyLayout().configJsonPath).writeAsString(
      '{"userSettings":{"theme":"dark","remoteControlHostname":"PC-B"}}',
    );

    final summary = await diffService.computeUncommittedDiff();
    expect(summary.hasBaseline, isTrue);
    expect(summary.addedCount, 1);
    expect(summary.modifiedCount, 2); // s1/SKILL.md + catalog.json
    expect(summary.deletedCount, 1);
    expect(diffService.uncommittedChangeCount, 4);

    final skillItem = summary.items.firstWhere(
      (e) => e.section == DiffSection.skill,
    );
    expect(skillItem.status, FileChangeStatus.modified);
    final skillDiff = await diffService.loadTextDiff(
      skillItem,
      maskSecrets: true,
    );
    expect(skillDiff, isNotNull);
    expect(skillDiff!.addedLines, 2);
    expect(skillDiff.removedLines, 1);

    final ruleItem = summary.items.firstWhere(
      (e) => e.section == DiffSection.rule,
    );
    expect(ruleItem.displayPath, 'GEMINI.md');
    expect(ruleItem.status, FileChangeStatus.added);

    // Verify catalog secret masking works while preserving diffability.
    final catItem = summary.items.firstWhere(
      (e) => e.section == DiffSection.catalog,
    );
    final catDiff = await diffService.loadTextDiff(catItem, maskSecrets: true);
    expect(catDiff, isNotNull);
    final joined = catDiff!.allLines.map((l) => l.text).join('\n');
    expect(joined, isNot(contains('secret-123')));
  });

  test('computePendingApplyDiff compares cache vs live and handles missing hook cache', () async {
    final backupService = createBackupService();
    final diffService = createDiffService(backupService);

    // Local-only Antigravity plugin (not in cache) MUST appear as deleted under full-mirror apply.
    final localOnlyPlugin = File(
      p.join(liveAgyPluginsDir.path, 'local-only', 'plugin.json'),
    );
    await localOnlyPlugin.parent.create(recursive: true);
    await localOnlyPlugin.writeAsString('{"name":"local-only"}');

    // Cached plugin differs from live plugin.
    final liveSharedManifest = File(
      p.join(liveAgyPluginsDir.path, 'shared-plugin', 'plugin.json'),
    );
    await liveSharedManifest.parent.create(recursive: true);
    await liveSharedManifest.writeAsString('{"name":"shared-plugin"}');
    final liveSharedPlugin = File(
      p.join(liveAgyPluginsDir.path, 'shared-plugin', 'index.js'),
    );
    await liveSharedPlugin.writeAsString('console.log("v1");\n');

    final cachedSharedManifest = File(
      p.join(cacheAgyPluginsDir.path, 'shared-plugin', 'plugin.json'),
    );
    await cachedSharedManifest.parent.create(recursive: true);
    await cachedSharedManifest.writeAsString('{"name":"shared-plugin"}');
    final cachedSharedPlugin = File(
      p.join(cacheAgyPluginsDir.path, 'shared-plugin', 'index.js'),
    );
    await cachedSharedPlugin.writeAsString('console.log("v2");\n');

    // Cached skill updates live skill; cached GEMINI.md updates rule.
    final cachedSkill = File(
      p.join(
        cacheResourceDir(AgentResourceKind.skill, SkillTarget.antigravity),
        's1',
        'SKILL.md',
      ),
    );
    await cachedSkill.parent.create(recursive: true);
    await cachedSkill.writeAsString('cached content\n');

    final cachedGemini = File(
      p.join(
        cacheResourceDir(AgentResourceKind.rule, SkillTarget.antigravity),
        'GEMINI.md',
      ),
    );
    await cachedGemini.parent.create(recursive: true);
    await cachedGemini.writeAsString('cached gemini rule\n');

    final summary = await diffService.computePendingApplyDiff();
    expect(summary.hasBaseline, isTrue);
    expect(
      summary.items.any(
        (e) =>
            e.section == DiffSection.antigravityPlugins &&
            e.displayPath == 'local-only/plugin.json' &&
            e.status == FileChangeStatus.deleted,
      ),
      isTrue,
    );
    expect(
      summary.items.any(
        (e) =>
            e.section == DiffSection.antigravityPlugins &&
            e.displayPath == 'shared-plugin/index.js' &&
            e.status == FileChangeStatus.modified,
      ),
      isTrue,
    );
    expect(
      summary.items.any(
        (e) =>
            e.section == DiffSection.skill &&
            e.displayPath == 's1/SKILL.md' &&
            e.status == FileChangeStatus.modified,
      ),
      isTrue,
    );
    expect(
      summary.items.any(
        (e) =>
            e.section == DiffSection.rule &&
            e.displayPath == 'GEMINI.md' &&
            e.status == FileChangeStatus.added,
      ),
      isTrue,
    );
    // Empty hook cache must NOT wipe live hooks.json (matches SkillSyncService guard).
    expect(
      summary.items.any(
        (e) =>
            e.section == DiffSection.hook &&
            e.displayPath == 'hooks.json',
      ),
      isFalse,
    );
  });

  test('P0-05 computePendingApplyDiff respects empty skill/hook cache and legacy rules fallback', () async {
    final backupService = createBackupService();
    final diffService = createDiffService(backupService);

    // Non-empty plugin cache makes anyCacheFound=true while skill/hook caches stay empty.
    final cachedPlugin = File(
      p.join(cacheAgyPluginsDir.path, 'p1', 'plugin.json'),
    );
    await cachedPlugin.parent.create(recursive: true);
    await cachedPlugin.writeAsString('{"name":"p1"}');

    final liveSkill = File(
      p.join(
        liveResourcePath(AgentResourceKind.skill, SkillTarget.antigravity),
        'keep-skill',
        'SKILL.md',
      ),
    );
    await liveSkill.parent.create(recursive: true);
    await liveSkill.writeAsString('keep');

    // Legacy .mdc rule in cache should synthesize GEMINI.md preview.
    final legacyRule = File(
      p.join(
        cacheResourceDir(AgentResourceKind.rule, SkillTarget.antigravity),
        'legacy.mdc',
      ),
    );
    await legacyRule.parent.create(recursive: true);
    await legacyRule.writeAsString('---\ndescription: Legacy Rule\n---\n\nAlways test.\n');

    final summary = await diffService.computePendingApplyDiff();
    expect(summary.hasBaseline, isTrue);
    expect(
      summary.items.any((e) => e.section == DiffSection.skill),
      isFalse,
    );
    expect(
      summary.items.any((e) => e.section == DiffSection.hook),
      isFalse,
    );
    expect(
      summary.items.any(
        (e) =>
            e.section == DiffSection.rule &&
            e.displayPath == 'GEMINI.md' &&
            e.status == FileChangeStatus.added,
      ),
      isTrue,
    );

    // Once hook cache is non-empty, deletions of extra live hook scripts appear.
    final cachedHookJson = File(
      p.join(
        cacheResourceDir(AgentResourceKind.hook, SkillTarget.antigravity),
        'hooks.json',
      ),
    );
    await cachedHookJson.parent.create(recursive: true);
    await cachedHookJson.writeAsString('{"hooks":{}}');
    final liveHookScript = File(
      p.join(liveAgyConfigDir.path, 'hooks', 'extra.mjs'),
    );
    await liveHookScript.parent.create(recursive: true);
    await liveHookScript.writeAsString('// extra');

    final afterHookCache = await diffService.computePendingApplyDiff();
    expect(
      afterHookCache.items.any(
        (e) =>
            e.section == DiffSection.hook &&
            e.displayPath == 'hooks/extra.mjs' &&
            e.status == FileChangeStatus.deleted,
      ),
      isTrue,
    );
  });

  test('P0-05 restoreFileFromBefore keeps local config.json fields when before is null', () async {
    final backupService = createBackupService();
    final diffService = createDiffService(backupService);

    final liveConfig = File(agyLayout().configJsonPath);
    await liveConfig.parent.create(recursive: true);
    await liveConfig.writeAsString(
      jsonEncode({
        'plugins': {'demo': {'enabled': true}},
        'userSettings': {'remoteControlHostname': 'KEEP-HOST'},
      }),
    );

    final item = FileDiffItem(
      key:
          '${ConfigBackupPaths.antigravityPluginsZipDir}/${AntigravityConfigSync.bundleDirName}/${AntigravityConfigSync.configJsonRelative}',
      section: DiffSection.antigravityPlugins,
      displayPath: '.antigravity-config/config.json',
      status: FileChangeStatus.added,
      canRestoreFromBefore: true,
    );
    final res = await diffService.restoreFileFromBefore(item);
    expect(res.ok, isTrue, reason: res.message);
    expect(await liveConfig.exists(), isTrue);
    final remaining = jsonDecode(await liveConfig.readAsString()) as Map;
    expect(
      (remaining['userSettings'] as Map)['remoteControlHostname'],
      'KEEP-HOST',
    );
    expect(remaining.containsKey('plugins'), isFalse);

    // Malformed local config.json must NOT be deleted on restore.
    await liveConfig.writeAsString('{broken json');
    final badRes = await diffService.restoreFileFromBefore(item);
    expect(badRes.ok, isFalse);
    expect(await liveConfig.exists(), isTrue);
  });

  test('P0-05 malformed local config.json does not crash Diff or ConfigBackup export', () async {
    final backupService = createBackupService();
    final diffService = createDiffService(backupService);

    final liveConfig = File(agyLayout().configJsonPath);
    await liveConfig.parent.create(recursive: true);
    await liveConfig.writeAsString('{not-valid-json');
    final skillFile = File(
      p.join(
        liveResourcePath(AgentResourceKind.skill, SkillTarget.antigravity),
        'ok-skill',
        'SKILL.md',
      ),
    );
    await skillFile.parent.create(recursive: true);
    await skillFile.writeAsString('# ok');

    final zipOut = p.join(tempRoot.path, 'malformed_cfg_export.zip');
    final exportRes = await backupService.exportToZip(
      zipPath: zipOut,
      servers: const [],
    );
    expect(exportRes.ok, isTrue, reason: exportRes.message);

    final diffSummary = await diffService.computeBackupDiff(
      beforeZipPath: zipOut,
    );
    expect(diffSummary.hasBaseline, isTrue);
  });

  test('P0-05 computeBackupDiff rejects malicious traversal entries in backup ZIP safely', () async {
    final backupService = createBackupService();
    final diffService = createDiffService(backupService);

    final badZip = File(p.join(tempRoot.path, 'traversal_backup.zip'));
    final archive = Archive()
      ..addFile(ArchiveFile.string('manifest.json', '{"formatVersion":1,"exportedAt":"2026-01-01T00:00:00Z","appName":"Hub"}'))
      ..addFile(ArchiveFile.string('../escape.txt', 'evil'))
      ..addFile(ArchiveFile.string('resources/skills/antigravity/ok/SKILL.md', '# ok'));
    await badZip.writeAsBytes(ZipEncoder().encodeBytes(archive));

    final summary = await diffService.computeBackupDiff(
      beforeZipPath: badZip.path,
    );
    expect(summary.hasBaseline, isTrue);
    expect(
      summary.items.any((e) => e.key.contains('escape.txt')),
      isFalse,
    );
    expect(
      summary.items.any((e) => e.displayPath == 'ok/SKILL.md'),
      isTrue,
    );
  });

  test('P0-05 computePendingApplyDiff treats empty or dot-only cache dirs as empty and classifies legacy codex AGENTS.md', () async {
    final backupService = createBackupService();
    final diffService = createDiffService(backupService);

    final emptySkillCache = Directory(
      cacheResourceDir(AgentResourceKind.skill, SkillTarget.antigravity),
    )..createSync(recursive: true);
    File(p.join(emptySkillCache.path, '.keep')).writeAsStringSync('');

    final emptySummary = await diffService.computePendingApplyDiff();
    expect(emptySummary.hasBaseline, isFalse);

    final legacyZip = File(p.join(tempRoot.path, 'legacy_codex_agents.zip'));
    final archive = Archive()
      ..addFile(
        ArchiveFile.string(
          'manifest.json',
          '{"formatVersion":1,"exportedAt":"2026-01-01T00:00:00Z","appName":"Hub"}',
        ),
      )
      ..addFile(
        ArchiveFile.string(
          'resources/rules/codex/AGENTS.md',
          '# Legacy Codex Rules\n',
        ),
      );
    await legacyZip.writeAsBytes(ZipEncoder().encodeBytes(archive));

    final backupSummary = await diffService.computeBackupDiff(
      beforeZipPath: legacyZip.path,
    );
    expect(backupSummary.hasBaseline, isTrue);
    expect(
      backupSummary.items.any(
        (e) =>
            e.section == DiffSection.codexAgents &&
            e.displayPath == 'AGENTS.md',
      ),
      isTrue,
    );
  });

  test('P1-02 captureSyncBaseline invalidates cached baseline snapshot and detects subsequent edits', () async {
    final backupService = createBackupService();
    final diffService = createDiffService(backupService);

    final skillFile = File(
      p.join(
        liveResourcePath(AgentResourceKind.skill, SkillTarget.antigravity),
        'cache-test',
        'SKILL.md',
      ),
    );
    await skillFile.parent.create(recursive: true);
    await skillFile.writeAsString('v1');
    await diffService.captureSyncBaseline();

    final clean = await diffService.computeUncommittedDiff();
    expect(clean.items, isEmpty);

    await skillFile.writeAsString('v2-changed');
    final dirty = await diffService.computeUncommittedDiff();
    expect(
      dirty.items.any(
        (e) =>
            e.displayPath == 'cache-test/SKILL.md' &&
            e.status == FileChangeStatus.modified,
      ),
      isTrue,
    );

    await diffService.captureSyncBaseline();
    final reclean = await diffService.computeUncommittedDiff();
    expect(reclean.items, isEmpty);
  });

  test('computePendingApplyDiff avoids false positive on semantically equal Antigravity config.json', () async {
    final backupService = createBackupService();
    final diffService = createDiffService(backupService);

    final cachedConfigDir = Directory(
      p.join(cacheAgyPluginsDir.path, AntigravityConfigSync.bundleDirName),
    );
    await cachedConfigDir.create(recursive: true);
    await File(
      p.join(cachedConfigDir.path, AntigravityConfigSync.configJsonRelative),
    ).writeAsString('{\n  "userSettings": {\n    "theme": "dark"\n  }\n}');

    final summary = await diffService.computePendingApplyDiff();
    expect(summary.hasBaseline, isTrue);
    expect(
      summary.items.any(
        (e) =>
            e.section == DiffSection.antigravityPlugins &&
            e.displayPath.endsWith('config.json'),
      ),
      isFalse,
    );
  });

  test('computePendingApplyDiff previews plugin_data deletions when cached .antigravity-config lacks plugin_data/', () async {
    final backupService = createBackupService();
    final diffService = createDiffService(backupService);

    final cachedConfigDir = Directory(
      p.join(cacheAgyPluginsDir.path, AntigravityConfigSync.bundleDirName),
    );
    await cachedConfigDir.create(recursive: true);
    await File(
      p.join(cachedConfigDir.path, AntigravityConfigSync.configJsonRelative),
    ).writeAsString('{"userSettings":{"theme":"dark"}}');

    final staleData = File(
      p.join(liveAgyHomeDir.path, 'antigravity', 'plugin_data', 'agy-powertools', 'settings.json'),
    );
    await staleData.parent.create(recursive: true);
    await staleData.writeAsString('{"stale":true}');
    final excludedCreds = File(
      p.join(liveAgyHomeDir.path, 'antigravity', 'plugin_data', 'agy-powertools', 'accounts.json'),
    );
    await excludedCreds.writeAsString('{"secret":1}');

    final summary = await diffService.computePendingApplyDiff();
    expect(summary.hasBaseline, isTrue);
    expect(
      summary.items.any(
        (e) =>
            e.section == DiffSection.antigravityPlugins &&
            e.displayPath == '.antigravity-config/plugin_data/agy-powertools/settings.json' &&
            e.status == FileChangeStatus.deleted,
      ),
      isTrue,
    );
    expect(
      summary.items.any((e) => e.displayPath.endsWith('accounts.json')),
      isFalse,
    );
  });

  test('computeBackupDiff and restoreFileFromBefore restore edits, GEMINI.md & remove additions', () async {
    final backupService = createBackupService();
    final diffService = createDiffService(backupService);

    final geminiMd = File(
      liveResourcePath(AgentResourceKind.rule, SkillTarget.antigravity),
    );
    await geminiMd.writeAsString('initial gemini rule\n');

    final zip1 = p.join(backupDir.path, 'AgentHub-auto-backup-20261210-100000.zip');
    final export1 = await backupService.exportToZip(
      zipPath: zip1,
      servers: servers,
    );
    expect(export1.ok, isTrue);

    // Make live edits after backup.
    final skillFile = File(
      p.join(
        liveResourcePath(AgentResourceKind.skill, SkillTarget.antigravity),
        's1',
        'SKILL.md',
      ),
    );
    await skillFile.writeAsString('broken change\n');

    final extraSkill = File(
      p.join(
        liveResourcePath(AgentResourceKind.skill, SkillTarget.antigravity),
        'extra',
        'SKILL.md',
      ),
    );
    await extraSkill.parent.create(recursive: true);
    await extraSkill.writeAsString('temporary skill\n');

    await geminiMd.writeAsString('edited gemini rule\n');

    final hookJson = File(p.join(liveAgyConfigDir.path, 'hooks.json'));
    await hookJson.delete();

    final zip2 = p.join(backupDir.path, 'AgentHub-auto-backup-20261210-110000.zip');
    final export2 = await backupService.exportToZip(
      zipPath: zip2,
      servers: servers,
    );
    expect(export2.ok, isTrue);

    final archives = await diffService.listBackupArchives();
    expect(archives.length, 2);
    expect(archives.first.isAuto, isTrue);

    final zipToZip = await diffService.computeBackupDiff(
      beforeZipPath: zip1,
      afterZipPath: zip2,
    );
    expect(zipToZip.hasBaseline, isTrue);
    expect(zipToZip.items.every((e) => !e.canRestoreFromBefore), isTrue);

    final summary = await diffService.computeBackupDiff(beforeZipPath: zip1);
    expect(summary.hasBaseline, isTrue);
    expect(summary.items.length, 4);

    final modSkill = summary.items.firstWhere(
      (e) => e.section == DiffSection.skill && e.status == FileChangeStatus.modified,
    );
    expect((await diffService.restoreFileFromBefore(modSkill)).ok, isTrue);
    expect(await skillFile.readAsString(), 'line1\nline2\nline3\n');

    final addSkill = summary.items.firstWhere(
      (e) => e.section == DiffSection.skill && e.status == FileChangeStatus.added,
    );
    expect((await diffService.restoreFileFromBefore(addSkill)).ok, isTrue);
    expect(await extraSkill.exists(), isFalse);

    final modRule = summary.items.firstWhere(
      (e) => e.section == DiffSection.rule,
    );
    expect((await diffService.restoreFileFromBefore(modRule)).ok, isTrue);
    expect(await geminiMd.readAsString(), 'initial gemini rule\n');

    final delHook = summary.items.firstWhere(
      (e) => e.section == DiffSection.hook,
    );
    expect((await diffService.restoreFileFromBefore(delHook)).ok, isTrue);
    expect(await hookJson.readAsString(), '{"hooks":[]}\n');

    // Guard: reject Windows drive-letter / traversal keys in restoreFileFromBefore.
    final evilItem = FileDiffItem(
      key: 'resources/skills/antigravity/C:/evil.txt',
      section: DiffSection.skill,
      displayPath: 'C:/evil.txt',
      status: FileChangeStatus.modified,
      canRestoreFromBefore: true,
      before: SnapshotFileEntry(
        key: 'resources/skills/antigravity/C:/evil.txt',
        section: DiffSection.skill,
        displayPath: 'C:/evil.txt',
        sizeBytes: 3,
        sha256Hex: 'abc',
        loadBytes: () async => Uint8List.fromList([1, 2, 3]),
      ),
    );
    final evilRes = await diffService.restoreFileFromBefore(evilItem);
    expect(evilRes.ok, isFalse);
  });

  test('concurrent captureSyncBaseline calls serialize safely without losing baseline', () async {
    final backupService = createBackupService();
    final diffService = createDiffService(backupService);

    final results = await Future.wait([
      diffService.captureSyncBaseline(),
      diffService.captureSyncBaseline(),
      diffService.captureSyncBaseline(),
    ]);
    expect(results.every((r) => r.ok), isTrue);
    expect(await baselineZip.exists(), isTrue);
  });

  test('concurrent refreshUncommittedBadge coalesces and suppresses unchanged notifies', () async {
    final backupService = createBackupService();
    final diffService = createDiffService(backupService);
    await diffService.captureSyncBaseline();

    var notifications = 0;
    diffService.addListener(() => notifications += 1);

    await Future.wait([
      diffService.refreshUncommittedBadge(),
      diffService.refreshUncommittedBadge(),
      diffService.refreshUncommittedBadge(),
    ]);
    // 仅在首次建立基线状态未变更时不应触发多余通知（hasBaseline=true, count=0）
    // 即使 lastBaselineAt 从 capture 的 DateTime.now() 变为 manifest.exportedAt，
    // 再次刷新时必须保持 0 次通知！
    final afterFirstBatch = notifications;
    await Future.wait([
      diffService.refreshUncommittedBadge(),
      diffService.refreshUncommittedBadge(),
    ]);
    expect(notifications, afterFirstBatch);
    expect(diffService.uncommittedChangeCount, 0);
  });
}

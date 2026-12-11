import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mcp_hub/common/sync_pack_filter.dart';
import 'package:mcp_hub/features/antigravity_plugins/antigravity_config_sync.dart';
import 'package:mcp_hub/features/change_diff/change_diff.dart';
import 'package:mcp_hub/features/config_backup/config_backup.dart';
import 'package:mcp_hub/features/skill_sync/agent_resource_kind.dart';
import 'package:mcp_hub/features/skill_sync/cursor_hooks_bundle.dart';
import 'package:mcp_hub/features/skill_sync/skill_folder_copy.dart';
import 'package:mcp_hub/features/skill_sync/skill_target.dart';
import 'package:mcp_hub/models/mcp_server_entry.dart';
import 'package:mcp_hub/webdav/zip_directory_codec.dart';
import 'package:path/path.dart' as p;

void main() {
  late Directory temp;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('mcp_hub_sync_filter_');
  });

  tearDown(() async {
    if (await temp.exists()) {
      await temp.delete(recursive: true);
    }
  });

  group('SyncPackFilter & SyncIgnoreScope', () {
    test('默认过滤常见依赖与临时产物', () {
      expect(SyncPackFilter.shouldSkipSegment('node_modules'), isTrue);
      expect(SyncPackFilter.shouldSkipSegment('NODE_MODULES'), isTrue);
      expect(SyncPackFilter.shouldSkipSegment('.venv'), isTrue);
      expect(SyncPackFilter.shouldSkipSegment('venv'), isTrue);
      expect(SyncPackFilter.shouldSkipSegment('__pycache__'), isTrue);
      expect(SyncPackFilter.shouldSkipSegment('.git'), isTrue);

      expect(SyncPackFilter.shouldSkipFileName('a.pyc'), isTrue);
      expect(SyncPackFilter.shouldSkipFileName('a.pyo'), isTrue);
      expect(SyncPackFilter.shouldSkipFileName('dl.part'), isTrue);
      expect(SyncPackFilter.shouldSkipFileName('temp.tmp'), isTrue);
      expect(SyncPackFilter.shouldSkipFileName('Thumbs.db'), isTrue);
      expect(SyncPackFilter.shouldSkipFileName('.DS_Store'), isTrue);
      expect(SyncPackFilter.shouldSkipFileName('SKILL.md'), isFalse);

      expect(
        SyncPackFilter.hasDisallowedDotSegment('.syncignore', allowSyncIgnoreFile: true),
        isFalse,
      );
      expect(
        SyncPackFilter.hasDisallowedDotSegment('my-skill/.syncignore', allowSyncIgnoreFile: true),
        isFalse,
      );
      expect(
        SyncPackFilter.hasDisallowedDotSegment('.venv/.syncignore', allowSyncIgnoreFile: true),
        isTrue,
      );
      expect(
        SyncPackFilter.hasDisallowedDotSegment('.secret', allowSyncIgnoreFile: true),
        isTrue,
      );
    });

    test('.syncignore 解析 glob、目录约束与层级隔离', () async {
      final root = Directory(p.join(temp.path, 'skills'));
      final pptSkill = Directory(p.join(root.path, 'ppt-forguse-ref'));
      final otherSkill = Directory(p.join(root.path, 'other-skill'));
      await pptSkill.create(recursive: true);
      await otherSkill.create(recursive: true);

      await File(p.join(pptSkill.path, '.syncignore')).writeAsString('''
# comment line
vendor/ppt-master-*.zip
build/
*.log
''');

      var scope = await const SyncIgnoreScope.empty().enterDirectory(root, '');
      scope = await scope.enterDirectory(pptSkill, 'ppt-forguse-ref');

      expect(
        scope.matches('ppt-forguse-ref/vendor/ppt-master-123.zip', isDirectory: false),
        isTrue,
      );
      expect(
        scope.matches('ppt-forguse-ref/vendor/ppt-master/SKILL.md', isDirectory: false),
        isFalse,
      );
      expect(
        scope.matches('ppt-forguse-ref/build', isDirectory: true),
        isTrue,
      );
      expect(
        scope.matches('ppt-forguse-ref/build', isDirectory: false),
        isFalse,
      );
      expect(
        scope.matches('ppt-forguse-ref/nested/debug.log', isDirectory: false),
        isTrue,
      );
      expect(
        scope.matches('ppt-forguse-ref/.syncignore', isDirectory: false),
        isFalse,
      );
      // 另一个 skill 不受 ppt-forguse-ref/.syncignore 影响
      expect(
        scope.matches('other-skill/vendor/ppt-master-123.zip', isDirectory: false),
        isFalse,
      );
    });
  });

  group('ZipDirectoryCodec with useSyncPackFilter', () {
    test('打包跳过依赖/缓存和 .syncignore 匹配项，同时保留并解压 .syncignore', () async {
      final src = Directory(p.join(temp.path, 'src_skills'));
      final skill = Directory(p.join(src.path, 'ppt-forguse-ref'));
      await Directory(p.join(skill.path, 'vendor', 'ppt-master')).create(recursive: true);
      await Directory(p.join(skill.path, 'node_modules', 'playwright')).create(recursive: true);
      await Directory(p.join(skill.path, '.venv', 'Lib')).create(recursive: true);
      await Directory(p.join(skill.path, 'scripts', '__pycache__')).create(recursive: true);

      await File(p.join(skill.path, 'SKILL.md')).writeAsString('# ppt\n');
      await File(p.join(skill.path, '.syncignore')).writeAsString('vendor/ppt-master-*.zip\n');
      await File(p.join(skill.path, 'vendor', 'ppt-master-abc.zip')).writeAsString('zipdata');
      await File(p.join(skill.path, 'vendor', 'ppt-master', 'SKILL.md')).writeAsString('# master\n');
      await File(p.join(skill.path, 'node_modules', 'playwright', 'index.js')).writeAsString('js');
      await File(p.join(skill.path, '.venv', 'Lib', 'site.py')).writeAsString('py');
      await File(p.join(skill.path, 'scripts', 'run.py')).writeAsString('print(1)\n');
      await File(p.join(skill.path, 'scripts', '__pycache__', 'run.pyc')).writeAsString('bin');

      const codec = ZipDirectoryCodec();
      final zipPath = p.join(temp.path, 'skills.zip');
      await codec.packDirectory(
        sourceDir: src.path,
        zipPath: zipPath,
        useSyncPackFilter: true,
      );

      final dest = Directory(p.join(temp.path, 'dest_skills'));
      final extractedCount = await codec.extractTo(
        zipPath: zipPath,
        targetDir: dest.path,
        wipeTarget: true,
      );

      expect(extractedCount, 4);
      expect(File(p.join(dest.path, 'ppt-forguse-ref', 'SKILL.md')).existsSync(), isTrue);
      expect(File(p.join(dest.path, 'ppt-forguse-ref', '.syncignore')).existsSync(), isTrue);
      expect(File(p.join(dest.path, 'ppt-forguse-ref', 'vendor', 'ppt-master', 'SKILL.md')).existsSync(), isTrue);
      expect(File(p.join(dest.path, 'ppt-forguse-ref', 'scripts', 'run.py')).existsSync(), isTrue);

      expect(File(p.join(dest.path, 'ppt-forguse-ref', 'vendor', 'ppt-master-abc.zip')).existsSync(), isFalse);
      expect(Directory(p.join(dest.path, 'ppt-forguse-ref', 'node_modules')).existsSync(), isFalse);
      expect(Directory(p.join(dest.path, 'ppt-forguse-ref', '.venv')).existsSync(), isFalse);
      expect(Directory(p.join(dest.path, 'ppt-forguse-ref', 'scripts', '__pycache__')).existsSync(), isFalse);
    });
  });

  group('SkillFolderCopy filtering & target preservation', () {
    test('copyContents 过滤无用文件并传递 .syncignore；mirrorContents 保留目标端本地依赖同时删除旧文件', () async {
      final src = Directory(p.join(temp.path, 'cache_skills'));
      final dst = Directory(p.join(temp.path, 'target_skills'));
      final srcSkill = Directory(p.join(src.path, 'ppt-forguse-ref'));
      final dstSkill = Directory(p.join(dst.path, 'ppt-forguse-ref'));

      await Directory(p.join(srcSkill.path, 'node_modules', 'pkg')).create(recursive: true);
      await File(p.join(srcSkill.path, 'SKILL.md')).writeAsString('# v2\n');
      await File(p.join(srcSkill.path, '.syncignore')).writeAsString('vendor/*.zip\n');
      await Directory(p.join(srcSkill.path, 'vendor')).create(recursive: true);
      await File(p.join(srcSkill.path, 'vendor', 'ppt-master-old.zip')).writeAsString('skip');
      await File(p.join(srcSkill.path, 'node_modules', 'pkg', 'a.js')).writeAsString('skip');

      // 目标端已经安装好本机依赖 + 遗留的旧版常规文件
      await Directory(p.join(dstSkill.path, 'node_modules', 'playwright')).create(recursive: true);
      await File(p.join(dstSkill.path, 'node_modules', 'playwright', 'keep.js')).writeAsString('local');
      await Directory(p.join(dstSkill.path, 'venv', 'bin')).create(recursive: true);
      await File(p.join(dstSkill.path, 'venv', 'bin', 'python')).writeAsString('py');
      await File(p.join(dstSkill.path, 'obsolete.txt')).writeAsString('delete-me');

      const copy = SkillFolderCopy();
      final res = await copy.mirrorContents(
        sourceDir: src.path,
        targetDir: dst.path,
      );

      expect(res.copiedFiles, 2); // SKILL.md + .syncignore
      expect(res.deletedEntries, 1); // obsolete.txt
      expect(File(p.join(dstSkill.path, 'SKILL.md')).readAsStringSync(), '# v2\n');
      expect(File(p.join(dstSkill.path, '.syncignore')).existsSync(), isTrue);
      expect(File(p.join(dstSkill.path, 'vendor', 'ppt-master-old.zip')).existsSync(), isFalse);
      expect(Directory(p.join(dstSkill.path, 'node_modules', 'pkg')).existsSync(), isFalse);

      // 目标端原有的本地运行时与常规冗余项表现正确
      expect(File(p.join(dstSkill.path, 'node_modules', 'playwright', 'keep.js')).existsSync(), isTrue);
      expect(File(p.join(dstSkill.path, 'venv', 'bin', 'python')).existsSync(), isTrue);
      expect(File(p.join(dstSkill.path, 'obsolete.txt')).existsSync(), isFalse);
    });
  });

  group('ConfigBackupService & ChangeDiffService filtering', () {
    test('备份导出与内容指纹均忽略 node_modules 和 .syncignore 匹配项，且 ChangeDiff 不误报差异', () async {
      final agyHome = await Directory(p.join(temp.path, 'agy_home')).create(recursive: true);
      final agyConfig = await Directory(p.join(agyHome.path, 'config')).create(recursive: true);
      final liveSkills = await Directory(p.join(agyConfig.path, 'skills')).create(recursive: true);
      final cacheSkills = await Directory(p.join(temp.path, 'cache', 'skills')).create(recursive: true);
      final pluginsDir = await Directory(p.join(agyConfig.path, 'plugins')).create(recursive: true);
      final cachePluginsDir = await Directory(p.join(temp.path, 'cache', 'plugins')).create(recursive: true);
      final backupDir = await Directory(p.join(temp.path, 'backups')).create(recursive: true);
      final baselineZip = File(p.join(temp.path, 'baseline.zip'));
      final codexAgents = File(p.join(temp.path, 'AGENTS.md'));

      final livePpt = Directory(p.join(liveSkills.path, 'ppt-forguse-ref'));
      final cachePpt = Directory(p.join(cacheSkills.path, 'ppt-forguse-ref'));
      await Directory(p.join(livePpt.path, 'node_modules', 'pw')).create(recursive: true);
      await Directory(p.join(livePpt.path, 'vendor')).create(recursive: true);
      await cachePpt.create(recursive: true);

      await File(p.join(livePpt.path, 'SKILL.md')).writeAsString('# same\n');
      await File(p.join(livePpt.path, '.syncignore')).writeAsString('vendor/*.zip\n');
      await File(p.join(livePpt.path, 'vendor', 'ppt-master-cache.zip')).writeAsString('v1');
      await File(p.join(livePpt.path, 'node_modules', 'pw', 'index.js')).writeAsString('v1');

      await File(p.join(cachePpt.path, 'SKILL.md')).writeAsString('# same\n');
      await File(p.join(cachePpt.path, '.syncignore')).writeAsString('vendor/*.zip\n');

      String liveResource(AgentResourceKind r, SkillTarget t) => switch (r) {
        AgentResourceKind.skill => liveSkills.path,
        AgentResourceKind.rule => p.join(agyHome.path, 'GEMINI.md'),
        AgentResourceKind.hook => p.join(agyConfig.path, 'hooks'),
        AgentResourceKind.command => p.join(agyConfig.path, 'commands'),
      };
      String cacheResource(AgentResourceKind r, SkillTarget t) => switch (r) {
        AgentResourceKind.skill => cacheSkills.path,
        _ => p.join(temp.path, 'cache', r.wireName),
      };
      AntigravityConfigLayout layout() => AntigravityConfigLayout(
        homeDir: agyHome.path,
        configJsonPath: p.join(agyConfig.path, 'config.json'),
        sidecarsDir: p.join(agyConfig.path, 'sidecars'),
        pluginDataDir: p.join(agyHome.path, 'antigravity', 'plugin_data'),
      );

      final backupService = ConfigBackupService(
        resourceSourcesProvider: () sync* {
          yield ConfigBackupResourceSource(
            sourcePath: liveSkills.path,
            zipPath: ConfigBackupPaths.resourceZipDir(
              AgentResourceKind.skill,
              SkillTarget.antigravity,
            ),
          );
        },
        codexAgentsMdPathProvider: () => codexAgents.path,
        antigravityPluginsPathProvider: () => pluginsDir.path,
        antigravityConfigLayoutProvider: layout,
        cursorHooksLayoutProvider: () => CursorHooksLayout(configDirectory: agyConfig.path),
      );

      const servers = <McpServerEntry>[];
      final fpBefore = await backupService.contentFingerprint(servers: servers);

      // 修改被忽略文件不应改变指纹
      await File(p.join(livePpt.path, 'vendor', 'ppt-master-cache.zip')).writeAsString('v2-modified');
      await File(p.join(livePpt.path, 'node_modules', 'pw', 'index.js')).writeAsString('v2-modified');
      final fpAfter = await backupService.contentFingerprint(servers: servers);
      expect(fpAfter, fpBefore);

      final zipPath = p.join(backupDir.path, 'out.zip');
      final exportRes = await backupService.exportToZip(zipPath: zipPath, servers: servers);
      expect(exportRes.ok, isTrue);

      final archive = ZipDecoder().decodeBytes(await File(zipPath).readAsBytes());
      final names = archive.files.where((f) => f.isFile).map((f) => f.name).toList();
      expect(names.any((n) => n.contains('node_modules')), isFalse);
      expect(names.any((n) => n.contains('ppt-master-cache.zip')), isFalse);
      expect(names.any((n) => n.endsWith('ppt-forguse-ref/SKILL.md')), isTrue);
      expect(names.any((n) => n.endsWith('ppt-forguse-ref/.syncignore')), isTrue);

      final diffService = ChangeDiffService(
        loadServers: () async => servers,
        backupService: backupService,
        backupDirectoryProvider: () => backupDir.path,
        baselineZipPathProvider: () => baselineZip.path,
        liveResourcePathProvider: liveResource,
        cacheResourcePathProvider: cacheResource,
        cursorHooksLayoutProvider: () => CursorHooksLayout(configDirectory: agyConfig.path),
        codexAgentsMdPathProvider: () => codexAgents.path,
        antigravityPluginsPathProvider: () => pluginsDir.path,
        antigravityPluginsCachePathProvider: () => cachePluginsDir.path,
        antigravityConfigLayoutProvider: layout,
      );

      final diff = await diffService.computePendingApplyDiff();
      expect(diff.items, isEmpty);
    });
  });
}

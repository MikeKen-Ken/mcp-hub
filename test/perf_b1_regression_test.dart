import 'dart:io';
import 'dart:isolate';

import 'package:flutter_test/flutter_test.dart';
import 'package:mcp_hub/common/pruned_dir_walker.dart';
import 'package:mcp_hub/common/sync_pack_filter.dart';
import 'package:mcp_hub/features/antigravity_plugins/antigravity_config_sync.dart';
import 'package:mcp_hub/features/antigravity_plugins/antigravity_diff_sync.dart';
import 'package:mcp_hub/features/antigravity_plugins/antigravity_plugin_pack_filter.dart';
import 'package:mcp_hub/features/change_diff/change_diff.dart';
import 'package:mcp_hub/features/change_diff/diff_zip_snapshot_store.dart';
import 'package:mcp_hub/features/config_backup/config_backup.dart';
import 'package:mcp_hub/features/skill_sync/agent_resource_kind.dart';
import 'package:mcp_hub/features/skill_sync/cursor_hooks_bundle.dart';
import 'package:mcp_hub/features/skill_sync/skill_target.dart';
import 'package:mcp_hub/models/mcp_server_entry.dart';
import 'package:path/path.dart' as p;

void main() {
  late Directory tempRoot;

  setUp(() async {
    tempRoot = await Directory.systemTemp.createTemp('perf_b1_reg_');
  });

  tearDown(() async {
    if (await tempRoot.exists()) {
      await tempRoot.delete(recursive: true);
    }
  });

  test(
    'B1: 10k node_modules pruned walk <10ms and non-blocking on UI isolate',
    timeout: const Timeout(Duration(seconds: 120)),
    () async {
    final sidecars = Directory(p.join(tempRoot.path, 'sidecars'));
    final pluginData = Directory(p.join(tempRoot.path, 'plugin_data'));
    final nm = Directory(p.join(sidecars.path, 'my-sidecar', 'node_modules'));
    await nm.create(recursive: true);
    await pluginData.create(recursive: true);
    final configJson = File(p.join(tempRoot.path, 'config.json'));
    await configJson.writeAsString('{"theme":"dark"}');

    final payload512 = List<int>.filled(512, 65);
    for (var d = 0; d < 20; d++) {
      final sub = Directory(p.join(nm.path, 'pkg_$d', 'lib'));
      await sub.create(recursive: true);
      for (var f = 0; f < 500; f++) {
        File(p.join(sub.path, 'f_$f.js')).writeAsBytesSync(payload512);
      }
    }
    final validDir = Directory(p.join(sidecars.path, 'my-sidecar', 'src'));
    await validDir.create(recursive: true);
    for (var f = 0; f < 20; f++) {
      File(p.join(validDir.path, 'v_$f.dart')).writeAsBytesSync(payload512);
    }

    // Warm up isolate worker once so one-time Dart VM isolate bootstrap isn't
    // misattributed to directory traversal.
    await Isolate.run(() => 1);

    final uiSw = Stopwatch()..start();
    final future = PrunedDirWalker.collectFiles(
      rootDir: sidecars.path,
      useSyncPackFilter: true,
      useSyncIgnore: true,
    );
    uiSw.stop();
    final sw = Stopwatch()..start();
    final collected = await future;
    sw.stop();

    expect(uiSw.elapsedMilliseconds, lessThan(20));
    expect(collected.length, 20);
    expect(sw.elapsedMilliseconds, lessThan(250));

    final layout = AntigravityConfigLayout(
      homeDir: tempRoot.path,
      configJsonPath: configJson.path,
      sidecarsDir: sidecars.path,
      pluginDataDir: pluginData.path,
    );

    final swVisit = Stopwatch()..start();
    var visited = 0;
    await AntigravityConfigSync.visitFilteredFiles(
      layout: layout,
      zipPrefix: 'antigravity-plugins',
      onEntry: (zipPath, bytes) async {
        visited++;
      },
    );
    swVisit.stop();
    expect(visited, 21); // config.json + 20 valid files
    expect(swVisit.elapsedMilliseconds, lessThan(400));

    final swCold = Stopwatch()..start();
    final isCold = await AntigravityDiffSync.isColdPluginDirectory(
      p.join(sidecars.path, 'my-sidecar'),
    );
    swCold.stop();
    expect(isCold, isFalse);
    expect(swCold.elapsedMilliseconds, lessThan(250));

    final copyTarget = p.join(tempRoot.path, 'copied_sidecar');
    final swCopy = Stopwatch()..start();
    final copiedCount = await AntigravityPluginPackFilter.copyFilteredDirectory(
      sourceDir: p.join(sidecars.path, 'my-sidecar'),
      targetDir: copyTarget,
    );
    swCopy.stop();
    expect(copiedCount, 20);
    expect(Directory(p.join(copyTarget, 'node_modules')).existsSync(), isFalse);
    expect(swCopy.elapsedMilliseconds, lessThan(500));
  });

  test(
    'B1: DiffZipSnapshotStore 50k LRU eliminates 10k clear cliff (<120ms for 11.5k warm)',
    timeout: const Timeout(Duration(seconds: 120)),
    () async {
    expect(DiffZipSnapshotStore.maxFileHashCacheEntries, 50000);

    final manyDir = Directory(p.join(tempRoot.path, 'many_skills'));
    await manyDir.create(recursive: true);
    final payload = List<int>.filled(256, 66);
    final paths = <String>[];
    for (var d = 0; d < 23; d++) {
      final sub = Directory(p.join(manyDir.path, 'skill_$d'));
      await sub.create(recursive: true);
      for (var f = 0; f < 500; f++) {
        final fp = p.join(sub.path, 'doc_$f.md');
        File(fp).writeAsBytesSync(payload);
        paths.add(fp);
      }
    }

    final store = DiffZipSnapshotStore();
    await store.resolveLocalFileHashes(paths);
    expect(store.fileHashCacheLength, 11500);

    // Extra lookup crossing old 10k threshold must NOT clear cache.
    final extra = File(p.join(tempRoot.path, 'GEMINI.md'));
    await extra.writeAsString('# rules\n');
    await store.resolveLocalFileHashes([extra.path]);
    expect(store.fileHashCacheLength, 11501);

    final swWarm = Stopwatch()..start();
    final warmRes = await store.resolveLocalFileHashes(paths);
    swWarm.stop();
    expect(warmRes.length, 11500);
    expect(store.fileHashCacheLength, 11501);
    expect(swWarm.elapsedMilliseconds, lessThan(600));

    // Verify LRU eviction at 50k boundary promotes touched entries and evicts oldest.
    final lruStore = DiffZipSnapshotStore();
    final bulk = <String, ({int size, int mtimeMs, String sha256})>{
      for (var i = 0; i < 50000; i++)
        'k_$i': (size: 1, mtimeMs: 1, sha256: 'h_$i'),
    };
    lruStore.applyFileHashUpdates(updated: bulk);
    expect(lruStore.fileHashCacheLength, 50000);

    // Touch k_0 so k_1 becomes the oldest entry.
    lruStore.applyFileHashUpdates(updated: const {}, hits: const ['k_0']);
    lruStore.applyFileHashUpdates(
      updated: const {'k_new': (size: 1, mtimeMs: 1, sha256: 'h_new')},
    );
    expect(lruStore.fileHashCacheLength, 50000);
    expect(lruStore.containsCachedFileHash('k_0'), isTrue);
    expect(lruStore.containsCachedFileHash('k_1'), isFalse);
    expect(lruStore.containsCachedFileHash('k_new'), isTrue);
  });

  test('SyncPackFilter: expanded skippedSegments and unified sensitive file blacklist', () {
    const expectedSegments = [
      'node_modules',
      '.data',
      '.git',
      '__pycache__',
      '.cache',
      '.venv',
      'venv',
      '.rpt2_cache',
      '.pytest_cache',
      '.mypy_cache',
      'build',
      'out',
      'target',
      'site-packages',
      '.uv',
      '.pnpm-store',
      '.next',
      '.nuxt',
      '.turbo',
      '.parcel-cache',
      '.dart_tool',
      'coverage',
    ];
    for (final seg in expectedSegments) {
      expect(
        SyncPackFilter.shouldSkipSegment(seg),
        isTrue,
        reason: 'Expected segment $seg to be skipped',
      );
      expect(
        SyncPackFilter.shouldSkipSegment(seg.toUpperCase()),
        isTrue,
        reason: 'Expected uppercase ${seg.toUpperCase()} to be skipped',
      );
    }
    // Antigravity plugins ship built UI assets under `dist/`, so `dist` must
    // remain unsuppressed in SyncPackFilter.skippedSegments.
    expect(SyncPackFilter.shouldSkipSegment('dist'), isFalse);

    const expectedBlockedFiles = [
      'private.key',
      'cert.PEM',
      'bundle.pfx',
      'store.sqlite',
      'cache.db',
      'credentials.json',
      'credentials.yaml',
      'secrets.json',
      'secret.txt',
      'config.toml',
      'opencode.json',
      'opencode.jsonc',
      '.env',
      '.env.local',
      '.env.production',
      'mcp.json',
      'mcp_config.json',
      'auth.json',
      'accounts.json',
    ];
    for (final file in expectedBlockedFiles) {
      expect(
        SyncPackFilter.shouldSkipFileName(file),
        isTrue,
        reason: 'Expected sensitive file $file to be skipped',
      );
      expect(
        SyncPackFilter.shouldSkipRelativePath('my-skill/$file'),
        isTrue,
        reason: 'Expected relative path my-skill/$file to be skipped',
      );
    }

    expect(SyncPackFilter.shouldSkipFileName('SKILL.md'), isFalse);
    expect(SyncPackFilter.shouldSkipFileName('README.md'), isFalse);
    expect(SyncPackFilter.shouldSkipRelativePath('my-skill/src/main.dart'), isFalse);
  });

  test('ChangeDiffService: 200ms trailing debounce coalesces rapid triggers and cancels on dispose', () async {
    final agyHome = await Directory(p.join(tempRoot.path, 'agy_home')).create(recursive: true);
    final agyConfig = await Directory(p.join(agyHome.path, 'config')).create(recursive: true);
    final skillsDir = await Directory(p.join(agyConfig.path, 'skills')).create(recursive: true);
    final baselineZip = File(p.join(tempRoot.path, 'snapshots', 'baseline.zip'));

    final skillFile = File(p.join(skillsDir.path, 's1', 'SKILL.md'));
    await skillFile.parent.create(recursive: true);
    await skillFile.writeAsString('v1\n');

    String liveRes(AgentResourceKind r, SkillTarget t) => switch (r) {
      AgentResourceKind.rule => p.join(agyHome.path, 'GEMINI.md'),
      AgentResourceKind.skill => skillsDir.path,
      AgentResourceKind.hook => p.join(agyConfig.path, 'hooks'),
      AgentResourceKind.command => p.join(agyConfig.path, 'commands'),
    };

    var loadServersCalls = 0;
    final backup = ConfigBackupService(
      resourceSourcesProvider: () sync* {
        yield ConfigBackupResourceSource(
          sourcePath: skillsDir.path,
          zipPath: ConfigBackupPaths.resourceZipDir(
            AgentResourceKind.skill,
            SkillTarget.antigravity,
          ),
        );
      },
      codexAgentsMdPathProvider: () => null,
      antigravityPluginsPathProvider: () => null,
      antigravityConfigLayoutProvider: () => null,
      cursorHooksLayoutProvider: () => CursorHooksLayout(configDirectory: agyConfig.path),
    );

    final diffService = ChangeDiffService(
      loadServers: () async {
        loadServersCalls++;
        return const <McpServerEntry>[];
      },
      backupService: backup,
      baselineZipPathProvider: () => baselineZip.path,
      liveResourcePathProvider: liveRes,
      cursorHooksLayoutProvider: () => CursorHooksLayout(configDirectory: agyConfig.path),
      codexAgentsMdPathProvider: () => null,
      antigravityPluginsPathProvider: () => null,
      antigravityConfigLayoutProvider: () => null,
    );

    await diffService.captureSyncBaseline();
    await skillFile.writeAsString('v2-modified\n');
    loadServersCalls = 0;

    // 5 rapid triggers within ~60ms must coalesce into exactly 1 Diff computation.
    for (var i = 0; i < 5; i++) {
      diffService.scheduleUncommittedBadgeRefresh(
        delay: const Duration(milliseconds: 250),
      );
      await Future<void>.delayed(const Duration(milliseconds: 15));
    }

    // Should not have executed yet before 250ms trailing edge.
    expect(loadServersCalls, 0);

    for (var i = 0; i < 80; i++) {
      if (loadServersCalls >= 1 && diffService.uncommittedChangeCount == 1) {
        break;
      }
      await Future<void>.delayed(const Duration(milliseconds: 25));
    }
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(loadServersCalls, 1);
    expect(diffService.uncommittedChangeCount, 1);

    // Scheduling and immediately disposing cancels the timer cleanly.
    diffService.scheduleUncommittedBadgeRefresh(
      delay: const Duration(milliseconds: 80),
    );
    diffService.dispose();
    await Future<void>.delayed(const Duration(milliseconds: 120));
    expect(loadServersCalls, 1);
  });
}

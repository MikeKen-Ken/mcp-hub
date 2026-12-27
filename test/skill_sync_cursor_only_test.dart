import 'dart:io';
import 'package:mcp_hub/services/mcp_paths_io.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:mcp_hub/common/sync_progress.dart';
import 'package:mcp_hub/features/skill_sync/agent_resource_kind.dart';
import 'package:mcp_hub/features/skill_sync/convert/cursor_to_codex_agents_converter.dart';
import 'package:mcp_hub/features/skill_sync/convert/cursor_to_codex_hooks_converter.dart';
import 'package:mcp_hub/features/skill_sync/convert/cursor_to_codex_skill_converter.dart';
import 'package:mcp_hub/features/skill_sync/convert/cursor_to_opencode_converter.dart';
import 'package:mcp_hub/features/skill_sync/cursor_hooks_bundle.dart';
import 'package:mcp_hub/features/skill_sync/skill_folder_copy.dart';
import 'package:mcp_hub/features/skill_sync/skill_sync_service.dart';
import 'package:mcp_hub/features/skill_sync/skill_target.dart';
import 'package:mcp_hub/features/skill_sync/skill_webdav_folder_sync.dart';
import 'package:mcp_hub/webdav/webdav_config.dart';
import 'package:webdav_client/webdav_client.dart';

Future<void> _withSkills(Future<void> Function() body) async {
  final home = await Directory.systemTemp.createTemp('agy-tmp-conversion-');
  try {
    await McpPaths.withProfile(home, () async {
      final source = Directory(McpPaths.antigravitySkillsPath);
      expect(p.isWithin(home.absolute.path, source.path), isTrue);
      await source.create(recursive: true);
      await body();
    });
  } finally {
    await home.delete(recursive: true);
  }
}

void main() {
  group('SkillSyncService Antigravity-only WebDAV', () {
    late SkillSyncService service;

    setUp(() {
      service = SkillSyncService(loadConfig: () async => WebDavConfig.empty);
    });

    test('拒绝将 Codex 作为 WebDAV 下载/上传目标', () async {
      final pull = await service.syncResourceFromWebDav(
        AgentResourceKind.skill,
        SkillTarget.codex,
      );
      expect(pull.ok, isFalse);
      expect(pull.message, contains('仅下载/上传 Antigravity'));

      final push = await service.pushResourceToWebDav(
        AgentResourceKind.rule,
        SkillTarget.codex,
      );
      expect(push.ok, isFalse);
      expect(push.message, contains('仅下载/上传 Antigravity'));
    });

    test('Hook 一键转换明确不支持 OpenCode', () async {
      final result = await service.convertFromCursor(
        AgentResourceKind.hook,
        target: SkillTarget.openCode,
      );
      expect(result.ok, isFalse);
      expect(result.message, contains('暂无 OpenCode'));
    });

    test('Command 一键转换明确不支持', () async {
      final result = await service.convertFromCursor(AgentResourceKind.command);
      expect(result.ok, isFalse);
      expect(result.message, contains('暂无 Codex 对等目录'));
    });

    test('上传直接读取 Antigravity 正式目录，不经缓存', () async {
      final temp = await Directory.systemTemp.createTemp('agy_push_');
      addTearDown(() async => temp.delete(recursive: true));
      final official = p.join(temp.path, 'official_skills');
      final cache = p.join(temp.path, 'cache_skills');
      final folderSync = _RecordingFolderSync();
      const configured = WebDavConfig(
        enabled: true,
        serverUrl: 'https://dav.example.com/',
        username: 'user',
        password: 'secret',
        remotePath: '/AgentHub',
        autoSync: false,
        autoPull: false,
        pollIntervalSeconds: WebDavConfig.defaultPollIntervalSeconds,
        pushDebounceSeconds: WebDavConfig.defaultPushDebounceSeconds,
      );
      final sync = SkillSyncService(
        loadConfig: () async => configured,
        folderSync: folderSync,
        cachePathResolver: (_, _) => cache,
        deployPathResolver: (_, _) => official,
      );

      final result = await sync.pushResourceToWebDav(
        AgentResourceKind.skill,
        SkillTarget.antigravity,
      );

      expect(result.ok, isTrue);
      expect(folderSync.pushCount, 1);
      expect(folderSync.pushedLocalDir, official);
      expect(folderSync.pushedLocalDir, isNot(cache));
      expect(folderSync.pushedResourceWire, 'skills');
      expect(result.message, contains('正式目录'));
    });

    test(
      '覆盖 Antigravity 后不自动转换；需显式一键转换',
      () => _withSkills(() async {
        final temp = await Directory.systemTemp.createTemp('agy_apply_');
        addTearDown(() async => temp.delete(recursive: true));
        var openCodeCalls = 0;
        final sync = SkillSyncService(
          loadConfig: () async => WebDavConfig.empty,
          folderCopy: const _NoopFolderCopy(),
          cachePathResolver: (_, _) => p.join(temp.path, 'cache'),
          deployPathResolver: (_, _) => p.join(temp.path, 'deploy'),
          openCodeConverter: _RecordingOpenCodeConverter(
            () => openCodeCalls += 1,
          ),
        );

        final apply = await sync.applyResourceFromCache(
          AgentResourceKind.skill,
        );
        expect(apply.ok, isTrue);
        expect(openCodeCalls, 0);
        expect(apply.message, contains('请使用「转换」'));

        final convert = await sync.convertResourceToAllTargets(
          AgentResourceKind.skill,
        );
        expect(convert.ok, isTrue);
        expect(openCodeCalls, 1);
        expect(convert.message, contains('OpenCode'));
      }),
    );

    test(
      '批量一键转换包含 Skill 到 Codex',
      () => _withSkills(() async {
        var codexSkillCalls = 0;
        var openCodeSkillCalls = 0;
        final sync = SkillSyncService(
          loadConfig: () async => WebDavConfig.empty,
          skillConverter: _RecordingCodexSkillConverter(
            () => codexSkillCalls += 1,
          ),
          agentsConverter: _NoopAgentsConverter(),
          hooksConverter: _NoopHooksConverter(),
          openCodeConverter: _RecordingOpenCodeConverter(
            () => openCodeSkillCalls += 1,
          ),
        );

        final result = await sync.convertAllFromCursor();

        expect(result.ok, isTrue);
        expect(codexSkillCalls, 1);
        expect(openCodeSkillCalls, 1);
        expect(result.message, contains('Codex'));
        expect(result.message, contains('OpenCode'));
      }),
    );
  });
}

class _RecordingCodexSkillConverter extends CursorToCodexSkillConverter {
  _RecordingCodexSkillConverter(this.onCall);

  final void Function() onCall;

  @override
  Future<CodexSkillConvertAllResult> convertAll({
    required String cursorSkillsDir,
    required String codexSkillsDir,
  }) async {
    onCall();
    return const CodexSkillConvertAllResult(items: []);
  }
}

class _NoopAgentsConverter extends CursorToCodexAgentsConverter {
  _NoopAgentsConverter();

  @override
  Future<List<CodexAgentsRuleItem>> convertAll({
    required String cursorRulesDir,
    required String agentsMdPath,
  }) async => const [];
}

class _NoopHooksConverter extends CursorToCodexHooksConverter {
  _NoopHooksConverter();

  @override
  Future<CodexHooksConvertResult> convertAll({
    required CursorHooksLayout cursor,
    required CursorHooksLayout codex,
    String? codexConfigTomlPath,
  }) async => const CodexHooksConvertResult(
    copiedFiles: 0,
    convertedHooks: 0,
    skippedEvents: [],
  );
}

class _NoopFolderCopy extends SkillFolderCopy {
  const _NoopFolderCopy();

  @override
  Future<SkillFolderCopyResult> mirrorContents({
    required String sourceDir,
    required String targetDir,
    bool skipDotEntries = true,
    bool applySyncPackFilter = true,
    Set<String> preserveNames = const {},
  }) async {
    return SkillFolderCopyResult(
      copiedFiles: 0,
      copiedDirs: 0,
      sourcePath: sourceDir,
      targetPath: targetDir,
    );
  }
}

class _RecordingOpenCodeConverter extends CursorToOpenCodeConverter {
  _RecordingOpenCodeConverter(this.onCall);

  final void Function() onCall;

  @override
  Future<OpenCodeSkillsConvertResult> convertSkills({
    required String sourceDir,
    required String targetDir,
  }) async {
    onCall();
    return const OpenCodeSkillsConvertResult(
      packages: 2,
      copiedFiles: 2,
      deletedEntries: 0,
    );
  }

  @override
  Future<OpenCodeConvertResult> convertAll({
    required String cursorSkillsDir,
    required String cursorRulesDir,
    required String cursorCommandsDir,
    required String openCodeSkillsDir,
    required String openCodeAgentsMdPath,
    required String openCodeCommandsDir,
  }) async {
    onCall();
    return const OpenCodeConvertResult(skills: 2, rules: 1, commands: 0);
  }
}

class _RecordingFolderSync extends SkillWebDavFolderSync {
  String? pushedLocalDir;
  String? pushedResourceWire;
  int pushCount = 0;

  @override
  Client? clientFor(WebDavConfig config) {
    if (!config.isConfigured) return null;
    return newClient(
      config.serverUrl,
      user: config.username,
      password: config.password,
    );
  }

  @override
  Future<int> pushFolder({
    required Client client,
    required WebDavConfig config,
    required String resourceWireName,
    required String localDir,
    void Function(int done, int total)? onProgress,
    SyncCancellationToken? cancellationToken,
  }) async {
    pushedLocalDir = localDir;
    pushedResourceWire = resourceWireName;
    pushCount += 1;
    return 0;
  }
}

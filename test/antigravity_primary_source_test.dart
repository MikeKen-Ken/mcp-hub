import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:mcp_hub/features/skill_sync/agent_resource_kind.dart';
import 'package:mcp_hub/features/skill_sync/convert/antigravity_to_cursor_converter.dart';
import 'package:mcp_hub/features/skill_sync/convert/cursor_rule_markdown.dart';
import 'package:mcp_hub/features/skill_sync/convert/cursor_to_codex_agents_converter.dart';
import 'package:mcp_hub/features/skill_sync/convert/cursor_to_codex_hooks_converter.dart';
import 'package:mcp_hub/features/skill_sync/convert/cursor_to_opencode_converter.dart';
import 'package:mcp_hub/features/skill_sync/cursor_hooks_bundle.dart';
import 'package:mcp_hub/features/skill_sync/skill_sync_service.dart';
import 'package:mcp_hub/features/skill_sync/skill_target.dart';
import 'package:mcp_hub/features/skill_sync/skill_webdav_folder_sync.dart';
import 'package:mcp_hub/webdav/webdav_config.dart';
import 'package:mcp_hub/webdav/webdav_zip_paths.dart';
import 'package:mcp_hub/webdav/webdav_zip_transfer.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:webdav_client/webdav_client.dart' as wd;

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });
  group('Antigravity primary source conversions', () {
    late Directory temp;

    setUp(() => temp = Directory.systemTemp.createTempSync('agy_primary_'));
    tearDown(() => temp.deleteSync(recursive: true));

    test('GEMINI.md single file converts to Cursor, Codex, and OpenCode', () async {
      final geminiMd = File(p.join(temp.path, '.gemini', 'GEMINI.md'));
      geminiMd.parent.createSync(recursive: true);
      geminiMd.writeAsStringSync('# 全局工作约定\n\n- 使用简体中文\n- 路径使用环境变量\n');

      final cursorRulesDir = p.join(temp.path, '.cursor', 'rules');
      final cursorCount = await const AntigravityToCursorConverter().convertRules(
        sourcePath: geminiMd.path,
        cursorRulesDir: cursorRulesDir,
      );
      expect(cursorCount, 1);
      final syncedMdc = File(
        p.join(cursorRulesDir, 'common', 'gemini-sync.mdc'),
      );
      expect(syncedMdc.existsSync(), isTrue);
      final mdcText = syncedMdc.readAsStringSync();
      expect(mdcText, contains('alwaysApply: true'));
      expect(mdcText, contains('使用简体中文'));

      final codexAgents = p.join(temp.path, '.codex', 'AGENTS.md');
      final codexItems = await const CursorToCodexAgentsConverter().convertAll(
        cursorRulesDir: geminiMd.path,
        agentsMdPath: codexAgents,
      );
      expect(codexItems, hasLength(1));
      expect(File(codexAgents).readAsStringSync(), contains('使用简体中文'));

      final openCodeAgents = p.join(temp.path, 'opencode', 'AGENTS.md');
      final openCodeCount = await const CursorToOpenCodeConverter().convertRules(
        sourceDir: geminiMd.path,
        targetPath: openCodeAgents,
      );
      expect(openCodeCount, 1);
      expect(File(openCodeAgents).readAsStringSync(), contains('路径使用环境变量'));
    });

    test('CursorRuleMarkdown strips legacy cursor-rules wrapper from GEMINI.md', () async {
      final geminiMd = File(p.join(temp.path, 'GEMINI.md'));
      geminiMd.writeAsStringSync(
        '${CursorRuleMarkdown.rulesBegin}\n'
        '# Rules converted from Cursor\n\n'
        'Antigravity applies `~/.gemini/GEMINI.md` globally.\n\n'
        '## 通用工作约定\n\n- Keep simple\n'
        '${CursorRuleMarkdown.rulesEnd}\n',
      );
      final rules = await CursorRuleMarkdown.loadGlobalRules(geminiMd.path);
      expect(rules, hasLength(1));
      expect(rules.single.body, contains('Keep simple'));
      expect(rules.single.body, isNot(contains('Rules converted from Cursor')));
    });

    test('AntigravityToCursorConverter mirrors skills and prunes removed managed skills', () async {
      final agySkills = Directory(p.join(temp.path, 'agy_skills'))..createSync();
      final cursorSkills = Directory(p.join(temp.path, 'cursor_skills'))..createSync();

      void writeSkill(Directory root, String name, String content) {
        final f = File(p.join(root.path, name, 'SKILL.md'));
        f.parent.createSync(recursive: true);
        f.writeAsStringSync(content);
      }

      writeSkill(agySkills, 'ken-skill-radar', '---\nname: ken-skill-radar\ndescription: Radar\n---\n');
      writeSkill(agySkills, 'stale-skill', '---\nname: stale-skill\ndescription: Stale\n---\n');
      writeSkill(cursorSkills, 'user-custom', '---\nname: user-custom\ndescription: Keep\n---\n');

      const converter = AntigravityToCursorConverter();
      final r1 = await converter.convertSkills(
        sourceDir: agySkills.path,
        targetDir: cursorSkills.path,
      );
      expect(r1.packages, 2);
      expect(File(p.join(cursorSkills.path, 'stale-skill', 'SKILL.md')).existsSync(), isTrue);
      expect(File(p.join(cursorSkills.path, 'user-custom', 'SKILL.md')).existsSync(), isTrue);

      Directory(p.join(agySkills.path, 'stale-skill')).deleteSync(recursive: true);
      final r2 = await converter.convertSkills(
        sourceDir: agySkills.path,
        targetDir: cursorSkills.path,
      );
      expect(r2.packages, 1);
      expect(r2.removedPackages, 1);
      expect(Directory(p.join(cursorSkills.path, 'stale-skill')).existsSync(), isFalse);
      expect(File(p.join(cursorSkills.path, 'user-custom', 'SKILL.md')).existsSync(), isTrue);
    });

    test('CursorToCodexHooksConverter reads Antigravity hooks.json format', () async {
      final agyCfg = Directory(p.join(temp.path, 'agy_cfg'))..createSync();
      final codexCfg = Directory(p.join(temp.path, 'codex_cfg'))..createSync();
      File(p.join(agyCfg.path, 'hooks', 'safety-guard.mjs'))
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('// guard');
      File(p.join(agyCfg.path, 'hooks.json')).writeAsStringSync(
        jsonEncode({
          'safety-guard': {
            'enabled': true,
            'PreToolUse': [
              {
                'matcher': 'run_command|read_file|write_file|edit_file',
                'hooks': [
                  {
                    'type': 'command',
                    'command': 'node ./hooks/safety-guard.mjs',
                    'timeout': 5,
                  },
                ],
              },
            ],
          },
          'cursor-glob-guard': {
            'enabled': true,
            'PreToolUse': [
              {
                'matcher': r'^(Glob|glob|glob_file_search)$',
                'hooks': [
                  {
                    'type': 'command',
                    'command': 'node ./hooks/block-unbounded-glob.mjs',
                    'timeout': 5,
                  },
                ],
              },
            ],
          },
          'disabled-hook': {
            'enabled': false,
            'Stop': [
              {
                'hooks': [
                  {'type': 'command', 'command': 'node ./hooks/noop.mjs'},
                ],
              },
            ],
          },
        }),
      );

      final result = await const CursorToCodexHooksConverter().convertAll(
        cursor: CursorHooksLayout(configDirectory: agyCfg.path),
        codex: CursorHooksLayout(configDirectory: codexCfg.path),
      );
      expect(result.convertedHooks, 1);
      expect(result.skippedEvents, ['PreToolUse(Glob)']);
      expect(File(p.join(codexCfg.path, 'hooks', 'safety-guard.mjs')).existsSync(), isTrue);
      final codexJson = jsonDecode(
        File(p.join(codexCfg.path, 'hooks.json')).readAsStringSync(),
      ) as Map<String, dynamic>;
      final pre = (codexJson['hooks'] as Map<String, dynamic>)['PreToolUse'] as List<dynamic>;
      expect(pre, hasLength(1));
      expect((pre.first as Map<String, dynamic>)['matcher'], 'Bash|Read|Write');
    });

    test('AntigravityToCursorConverter converts hooks.json and scripts to Cursor format', () async {
      final agyCfg = Directory(p.join(temp.path, 'agy_hooks'))..createSync();
      final cursorCfg = Directory(p.join(temp.path, 'cursor_hooks'))..createSync();
      File(p.join(agyCfg.path, 'hooks', 'guard.mjs'))
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('// guard');
      File(p.join(agyCfg.path, 'hooks.json')).writeAsStringSync(
        jsonEncode({
          'guard': {
            'enabled': true,
            'PreToolUse': [
              {
                'matcher': 'run_command|read_file|write_file|edit_file',
                'hooks': [
                  {
                    'type': 'command',
                    'command': 'node ~/.gemini/config/hooks/guard.mjs',
                    'timeout': 5,
                  },
                ],
              },
            ],
            'UserPromptSubmit': [
              {
                'hooks': [
                  {'type': 'command', 'command': 'node ./hooks/prompt.mjs'},
                ],
              },
            ],
          },
          'disabled-one': {
            'enabled': false,
            'Stop': [
              {
                'hooks': [
                  {'type': 'command', 'command': 'node ./hooks/skip.mjs'},
                ],
              },
            ],
          },
        }),
      );

      final result = await const AntigravityToCursorConverter().convertHooks(
        source: CursorHooksLayout(configDirectory: agyCfg.path),
        target: CursorHooksLayout(configDirectory: cursorCfg.path),
      );

      expect(result.convertedHooks, 2);
      expect(File(p.join(cursorCfg.path, 'hooks', 'guard.mjs')).existsSync(), isTrue);
      final decoded = jsonDecode(
        File(p.join(cursorCfg.path, 'hooks.json')).readAsStringSync(),
      ) as Map<String, dynamic>;
      expect(decoded['version'], 1);
      final hooks = decoded['hooks'] as Map<String, dynamic>;
      final pre = (hooks['preToolUse'] as List).single as Map<String, dynamic>;
      expect(pre['matcher'], 'Shell|Read|Write');
      expect(pre['command'], 'node ./hooks/guard.mjs');
      expect(hooks['beforeSubmitPrompt'], isNotEmpty);
      expect(hooks.containsKey('stop'), isFalse);
    });

    test('AntigravityToCursorConverter filters dangling-choice-guard, antigravityOnly, and targets', () async {
      final agyCfg = Directory(p.join(temp.path, 'agy_hooks_filter'))..createSync();
      final cursorCfg = Directory(p.join(temp.path, 'cursor_hooks_filter'))..createSync();
      File(p.join(agyCfg.path, 'hooks.json')).writeAsStringSync(
        jsonEncode({
          'guard': {
            'enabled': true,
            'PreToolUse': [
              {
                'matcher': 'run_command',
                'hooks': [
                  {'type': 'command', 'command': 'node ./hooks/guard.mjs'},
                ],
              },
            ],
          },
          'dangling-choice-guard': {
            'enabled': true,
            'Stop': [
              {
                'hooks': [
                  {'type': 'command', 'command': 'node ./hooks/dangling-choice-guard.mjs'},
                ],
              },
            ],
          },
          'agy-flag': {
            'enabled': true,
            'antigravityOnly': true,
            'Stop': [
              {
                'hooks': [
                  {'type': 'command', 'command': 'node ./hooks/agy.mjs'},
                ],
              },
            ],
          },
          'codex-only': {
            'enabled': true,
            'targets': ['codex'],
            'Stop': [
              {
                'hooks': [
                  {'type': 'command', 'command': 'node ./hooks/codex.mjs'},
                ],
              },
            ],
          },
        }),
      );

      final result = await const AntigravityToCursorConverter().convertHooks(
        source: CursorHooksLayout(configDirectory: agyCfg.path),
        target: CursorHooksLayout(configDirectory: cursorCfg.path),
      );
      expect(result.convertedHooks, 1);
      expect(
        result.skippedEvents,
        containsAll([
          'dangling-choice-guard(antigravity-only)',
          'agy-flag(antigravity-only)',
          'codex-only(target-filtered)',
        ]),
      );
      final decoded = jsonDecode(
        File(p.join(cursorCfg.path, 'hooks.json')).readAsStringSync(),
      ) as Map<String, dynamic>;
      expect((decoded['hooks'] as Map<String, dynamic>).containsKey('stop'), isFalse);
    });

    test('SkillSyncService pushes and applies single-file Antigravity GEMINI.md via WebDAV', () async {
      final geminiMd = File(p.join(temp.path, 'deploy', 'GEMINI.md'));
      geminiMd.parent.createSync(recursive: true);
      geminiMd.writeAsStringSync('# 全局工作约定\n\n- 简体中文\n');
      final cacheRules = Directory(p.join(temp.path, 'cache_rules'))..createSync();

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
      final fakeClient = _FakeWebDavClient();
      final transfer = _InMemoryTransfer(fakeClient);
      final service = SkillSyncService(
        loadConfig: () async => cfg,
        folderSync: SkillWebDavFolderSync(zipTransfer: transfer),
        cachePathResolver: (_, _) => cacheRules.path,
        deployPathResolver: (_, _) => geminiMd.path,
      );

      final pushRes = await service.pushResourceToWebDav(
        AgentResourceKind.rule,
        SkillTarget.antigravity,
      );
      expect(pushRes.ok, isTrue, reason: pushRes.message);
      expect(fakeClient.files.containsKey(WebDavZipPaths.resourceZip(cfg, 'rules')), isTrue);

      geminiMd.writeAsStringSync('# old');
      final pullRes = await service.syncResourceFromWebDav(
        AgentResourceKind.rule,
        SkillTarget.antigravity,
      );
      expect(pullRes.ok, isTrue, reason: pullRes.message);

      final applyRes = await service.applyResourceFromCache(AgentResourceKind.rule);
      expect(applyRes.ok, isTrue, reason: applyRes.message);
      expect(geminiMd.readAsStringSync(), contains('简体中文'));
    });
  });
}

class _FakeWebDavClient implements wd.Client {
  final Map<String, ({Uint8List bytes, String etag, DateTime mTime})> files = {};

  @override
  Future<List<wd.File>> readDir(String path, [Object? cancelToken]) async {
    final normDir = path.replaceAll('\\', '/').replaceAll(RegExp(r'/+$'), '');
    final prefix = normDir == '/' ? '/' : '$normDir/';
    final out = <wd.File>[];
    for (final entry in files.entries) {
      if (!entry.key.startsWith(prefix)) continue;
      final rest = entry.key.substring(prefix.length);
      if (rest.contains('/')) continue;
      out.add(
        wd.File(
          name: rest,
          path: entry.key,
          isDir: false,
          size: entry.value.bytes.length,
          eTag: entry.value.etag,
          mTime: entry.value.mTime,
        ),
      );
    }
    return out;
  }

  @override
  Future<void> mkdirAll(String path, [Object? cancelToken]) async {}

  @override
  Future<void> write(
    String path,
    Uint8List data, {
    void Function(int count, int total)? onProgress,
    Object? cancelToken,
  }) async {
    files[path] = (
      bytes: Uint8List.fromList(data),
      etag: '"etag-${files.length + 1}-${data.length}"',
      mTime: DateTime.now().toUtc(),
    );
  }

  @override
  Future<List<int>> read(
    String path, {
    void Function(int count, int total)? onProgress,
    Object? cancelToken,
  }) async {
    final found = files[path];
    if (found == null) throw Exception('404 Not Found: $path');
    return found.bytes;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _InMemoryTransfer extends WebDavZipTransfer {
  _InMemoryTransfer(this.fakeClient);
  final _FakeWebDavClient fakeClient;

  @override
  wd.Client? clientFor(WebDavConfig config) =>
      config.isConfigured ? fakeClient : null;
}

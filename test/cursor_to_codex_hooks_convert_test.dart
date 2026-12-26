import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mcp_hub/features/skill_sync/convert/cursor_to_codex_hooks_converter.dart';
import 'package:mcp_hub/features/skill_sync/cursor_hooks_bundle.dart';
import 'package:path/path.dart' as p;

void main() {
  late Directory temp;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('cursor_hooks_');
  });

  tearDown(() async {
    if (await temp.exists()) await temp.delete(recursive: true);
  });

  test('导出/应用只动 hooks.json 与 hooks/，不碰其它配置', () async {
    final cursorDir = Directory(p.join(temp.path, 'cursor'))..createSync();
    await File(
      p.join(cursorDir.path, 'mcp.json'),
    ).writeAsString('{"keep":true}');
    await File(
      p.join(cursorDir.path, 'hooks.json'),
    ).writeAsString('{"version":1,"hooks":{}}');
    await Directory(p.join(cursorDir.path, 'hooks')).create();
    await File(
      p.join(cursorDir.path, 'hooks', 'gate.sh'),
    ).writeAsString('#!/bin/sh\n');
    await File(
      p.join(cursorDir.path, 'hooks', 'stale.sh'),
    ).writeAsString('old');

    final layout = CursorHooksLayout(configDirectory: cursorDir.path);
    const bundle = CursorHooksBundle();
    final pack = Directory(p.join(temp.path, 'pack'));
    await bundle.exportFromLayout(layout: layout, bundleDir: pack.path);

    expect(await File(p.join(pack.path, 'hooks.json')).exists(), isTrue);
    expect(await File(p.join(pack.path, 'hooks', 'gate.sh')).exists(), isTrue);

    await File(p.join(pack.path, 'hooks', 'stale.sh')).delete();
    await File(p.join(pack.path, 'hooks', 'gate.sh')).writeAsString('new');

    await bundle.applyToLayout(bundleDir: pack.path, layout: layout);
    expect(
      await File(p.join(cursorDir.path, 'mcp.json')).readAsString(),
      '{"keep":true}',
    );
    expect(
      await File(p.join(cursorDir.path, 'hooks', 'gate.sh')).readAsString(),
      'new',
    );
    expect(
      await File(p.join(cursorDir.path, 'hooks', 'stale.sh')).exists(),
      isFalse,
    );
  });

  test('Cursor hooks.json 转成 Codex 三层结构并改写脚本路径', () async {
    final cursorDir = Directory(p.join(temp.path, 'cursor'))..createSync();
    final codexDir = Directory(p.join(temp.path, 'codex'))..createSync();
    await Directory(p.join(cursorDir.path, 'hooks')).create();
    await File(
      p.join(cursorDir.path, 'hooks', 'approve.sh'),
    ).writeAsString('echo ok');
    await File(p.join(cursorDir.path, 'hooks.json')).writeAsString(
      jsonEncode({
        'version': 1,
        'hooks': {
          'beforeShellExecution': [
            {
              'command': './hooks/approve.sh',
              'matcher': 'curl|wget',
              'timeout': 12,
            },
          ],
          'beforeSubmitPrompt': [
            {'command': 'hooks/prompt.sh'},
          ],
          'afterAgentThought': [
            {'command': './hooks/thought.sh'},
          ],
        },
      }),
    );

    final toml = File(p.join(codexDir.path, 'config.toml'));
    await toml.writeAsString('[features]\nrmcp_client = true\n');

    final result = await const CursorToCodexHooksConverter().convertAll(
      cursor: CursorHooksLayout(configDirectory: cursorDir.path),
      codex: CursorHooksLayout(configDirectory: codexDir.path),
      codexConfigTomlPath: toml.path,
    );

    expect(result.convertedHooks, 2);
    expect(result.skippedEvents, ['afterAgentThought']);
    expect(result.enabledFeatureFlag, isTrue);
    expect(
      await File(p.join(codexDir.path, 'hooks', 'approve.sh')).exists(),
      isTrue,
    );

    final decoded =
        jsonDecode(
              await File(p.join(codexDir.path, 'hooks.json')).readAsString(),
            )
            as Map<String, dynamic>;
    final hooks = decoded['hooks'] as Map<String, dynamic>;
    final preTool = (hooks['PreToolUse'] as List).first as Map<String, dynamic>;
    expect(preTool['matcher'], 'Bash');
    final handler = (preTool['hooks'] as List).first as Map<String, dynamic>;
    expect(handler['command'], '~/.codex/hooks/approve.sh');
    expect(handler['commandWindows'], r'"%USERPROFILE%\.codex\hooks\approve.sh"');
    expect(handler['timeout'], 12);

    final submit = hooks['UserPromptSubmit'] as List;
    expect(submit, isNotEmpty);
    expect(await toml.readAsString(), contains('hooks = true'));
  });

  test('迁移旧的 Codex Hook feature flag', () async {
    final cursorDir = Directory(p.join(temp.path, 'cursor'))..createSync();
    final codexDir = Directory(p.join(temp.path, 'codex'))..createSync();
    await File(p.join(cursorDir.path, 'hooks.json')).writeAsString(
      '{"version":1,"hooks":{}}',
    );
    final toml = File(p.join(codexDir.path, 'config.toml'));
    await toml.writeAsString('[features]\ncodex_hooks = true\nrmcp_client = true\n');

    await const CursorToCodexHooksConverter().convertAll(
      cursor: CursorHooksLayout(configDirectory: cursorDir.path),
      codex: CursorHooksLayout(configDirectory: codexDir.path),
      codexConfigTomlPath: toml.path,
    );

    final config = await toml.readAsString();
    expect(config, contains('hooks = true'));
    expect(config, isNot(contains('codex_hooks')));
    expect(config, contains('rmcp_client = true'));
  });

  test('跳过仅匹配 Cursor Glob 的 preToolUse Hook', () async {
    final cursorDir = Directory(p.join(temp.path, 'cursor'))..createSync();
    final codexDir = Directory(p.join(temp.path, 'codex'))..createSync();
    await File(p.join(cursorDir.path, 'hooks.json')).writeAsString(
      jsonEncode({
        'version': 1,
        'hooks': {
          'preToolUse': [
            {
              'command': 'node ./hooks/block-unbounded-glob.mjs',
              'matcher': '^(Glob|glob|glob_file_search)\$',
              'timeout': 5,
            },
          ],
        },
      }),
    );

    final result = await const CursorToCodexHooksConverter().convertAll(
      cursor: CursorHooksLayout(configDirectory: cursorDir.path),
      codex: CursorHooksLayout(configDirectory: codexDir.path),
    );

    expect(result.convertedHooks, 0);
    expect(result.skippedEvents, ['preToolUse(Glob)']);
    final decoded =
        jsonDecode(
              await File(p.join(codexDir.path, 'hooks.json')).readAsString(),
            )
            as Map<String, dynamic>;
    expect(decoded['hooks'], isEmpty);
  });

  test('relocateHookCommand 识别多种相对路径', () {
    final relocated = CursorToCodexHooksConverter.relocateHookCommand(
      'python3 ./hooks/check.py',
    );
    expect(relocated.unix, 'python3 ~/.codex/hooks/check.py');
    expect(relocated.windows, r'python3 "%USERPROFILE%\.codex\hooks\check.py"');

    final tildeAgy = CursorToCodexHooksConverter.relocateHookCommand(
      'node ~/.gemini/config/hooks/safety-guard.mjs',
    );
    expect(tildeAgy.unix, 'node ~/.codex/hooks/safety-guard.mjs');
    expect(tildeAgy.windows, r'node "%USERPROFILE%\.codex\hooks\safety-guard.mjs"');

    final envVarWin = CursorToCodexHooksConverter.relocateHookCommand(
      r'node "%USERPROFILE%\.gemini\config\hooks\safety-guard.mjs"',
    );
    expect(envVarWin.unix, 'node "~/.codex/hooks/safety-guard.mjs"');
    expect(envVarWin.windows, r'node "%USERPROFILE%\.codex\hooks\safety-guard.mjs"');
  });

  test('Antigravity UserPromptSubmit 与 SessionEnd 事件映射到 Codex', () async {
    final agyDir = Directory(p.join(temp.path, 'agy'))..createSync();
    final codexDir = Directory(p.join(temp.path, 'codex'))..createSync();
    await File(p.join(agyDir.path, 'hooks.json')).writeAsString(
      jsonEncode({
        'lifecycle-hook': {
          'enabled': true,
          'UserPromptSubmit': [
            {
              'hooks': [
                {'type': 'command', 'command': 'node ./hooks/prompt.mjs'},
              ],
            },
          ],
          'SessionEnd': [
            {
              'hooks': [
                {'type': 'command', 'command': 'node ./hooks/end.mjs'},
              ],
            },
          ],
        },
      }),
    );

    final result = await const CursorToCodexHooksConverter().convertAll(
      cursor: CursorHooksLayout(configDirectory: agyDir.path),
      codex: CursorHooksLayout(configDirectory: codexDir.path),
    );

    expect(result.convertedHooks, 2);
    expect(result.skippedEvents, isEmpty);
    final decoded =
        jsonDecode(
              await File(p.join(codexDir.path, 'hooks.json')).readAsString(),
            )
            as Map<String, dynamic>;
    final hooks = decoded['hooks'] as Map<String, dynamic>;
    expect(hooks['UserPromptSubmit'], isNotEmpty);
    expect(hooks['SessionEnd'], isNotEmpty);
  });

  test('跳过 dangling-choice-guard、antigravityOnly 与 targets 不匹配的 Hook', () async {
    final agyDir = Directory(p.join(temp.path, 'agy_filter'))..createSync();
    final codexDir = Directory(p.join(temp.path, 'codex_filter'))..createSync();
    await File(p.join(agyDir.path, 'hooks.json')).writeAsString(
      jsonEncode({
        'safety-guard': {
          'enabled': true,
          'PreToolUse': [
            {
              'matcher': 'run_command|read_file|view_file',
              'hooks': [
                {
                  'type': 'command',
                  'command': r'node "%USERPROFILE%\.gemini\config\hooks\safety-guard.mjs"',
                },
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
        'custom-agy-only': {
          'enabled': true,
          'antigravityOnly': true,
          'Stop': [
            {
              'hooks': [
                {'type': 'command', 'command': 'node ./hooks/custom.mjs'},
              ],
            },
          ],
        },
        'cursor-only': {
          'enabled': true,
          'targets': ['cursor'],
          'Stop': [
            {
              'hooks': [
                {'type': 'command', 'command': 'node ./hooks/cursor-only.mjs'},
              ],
            },
          ],
        },
      }),
    );

    final result = await const CursorToCodexHooksConverter().convertAll(
      cursor: CursorHooksLayout(configDirectory: agyDir.path),
      codex: CursorHooksLayout(configDirectory: codexDir.path),
    );

    expect(result.convertedHooks, 1);
    expect(
      result.skippedEvents,
      containsAll([
        'dangling-choice-guard(antigravity-only)',
        'custom-agy-only(antigravity-only)',
        'cursor-only(target-filtered)',
      ]),
    );
    final decoded =
        jsonDecode(
              await File(p.join(codexDir.path, 'hooks.json')).readAsString(),
            )
            as Map<String, dynamic>;
    final hooks = decoded['hooks'] as Map<String, dynamic>;
    expect(hooks.containsKey('Stop'), isFalse);
    final pre = (hooks['PreToolUse'] as List).single as Map<String, dynamic>;
    expect(pre['matcher'], 'Bash|Read');
    final handler = (pre['hooks'] as List).single as Map<String, dynamic>;
    expect(handler['statusMessage'], 'safety-guard.mjs');
  });

  test('Codex hooks.json 二次转换内容未变化时不重写 mtime', () async {
    final agyDir = Directory(p.join(temp.path, 'agy_idem'))..createSync();
    final codexDir = Directory(p.join(temp.path, 'codex_idem'))..createSync();
    await File(p.join(agyDir.path, 'hooks.json')).writeAsString(
      jsonEncode({
        'safety-guard': {
          'enabled': true,
          'PreToolUse': [
            {
              'matcher': 'run_command',
              'hooks': [
                {'type': 'command', 'command': 'node ./hooks/safety-guard.mjs'},
              ],
            },
          ],
        },
      }),
    );

    const converter = CursorToCodexHooksConverter();
    await converter.convertAll(
      cursor: CursorHooksLayout(configDirectory: agyDir.path),
      codex: CursorHooksLayout(configDirectory: codexDir.path),
    );
    final outFile = File(p.join(codexDir.path, 'hooks.json'));
    final fixed = DateTime.utc(2025, 1, 2, 3, 4, 5);
    await outFile.setLastModified(fixed);

    await converter.convertAll(
      cursor: CursorHooksLayout(configDirectory: agyDir.path),
      codex: CursorHooksLayout(configDirectory: codexDir.path),
    );
    expect((await outFile.lastModified()).toUtc(), fixed);
  });
}

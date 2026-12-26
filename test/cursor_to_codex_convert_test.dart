import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mcp_hub/features/skill_sync/convert/cursor_rule_markdown.dart';
import 'package:mcp_hub/features/skill_sync/convert/cursor_to_codex_agents_converter.dart';
import 'package:mcp_hub/features/skill_sync/convert/cursor_to_codex_skill_converter.dart';
import 'package:mcp_hub/features/skill_sync/convert/skill_md_document.dart';
import 'package:path/path.dart' as p;

void main() {
  group('SkillMdDocument', () {
    test('解析 name/description 与一级标题', () {
      const raw = '''
---
name: daily-report
description: 根据提交生成日报。用户要求生成日报时使用。
---

# 生成工作日报

正文
''';
      final doc = SkillMdDocument.parse(raw);
      expect(doc.name, 'daily-report');
      expect(doc.description, contains('根据提交生成日报'));
      expect(doc.title, '生成工作日报');
      expect(doc.body, startsWith('# 生成工作日报'));
      expect(doc.disableModelInvocation, isNull);
      expect(doc.allowImplicitInvocationFromFrontmatter, isNull);
    });

    test('解析 description: >- 折行，且不把正文里的 name: 当成新键', () {
      final doc = SkillMdDocument.parse('''
---
name: kanban-complete-tasks
description: >-
  完成看板最新一张卡：自动区分咨询、实施与返工，提交 Git 后送交人工确认，不推送。
  支持直接输入项目名或 name:<项目名或id>；无参数时使用看板当前打开的项目。
disable-model-invocation: true
---

# 看板：做最新一条
''');
      expect(doc.description, contains('完成看板最新一张卡'));
      expect(doc.description, contains('name:<项目名或id>'));
      expect(doc.description, isNot(equals('>-')));
      expect(doc.disableModelInvocation, isTrue);
      expect(doc.allowImplicitInvocationFromFrontmatter, isFalse);
    });

    test('解析 disable-model-invocation 并推导 Codex 策略', () {
      final disabled = SkillMdDocument.parse('''
---
name: gated
disable-model-invocation: true
---

# 需显式调用
''');
      expect(disabled.disableModelInvocation, isTrue);
      expect(disabled.allowImplicitInvocationFromFrontmatter, isFalse);

      final enabled = SkillMdDocument.parse('''
---
name: open
disable-model-invocation: false
---

# 可隐式调用
''');
      expect(enabled.disableModelInvocation, isFalse);
      expect(enabled.allowImplicitInvocationFromFrontmatter, isTrue);
    });

    test('处理 UTF-8 BOM、反转义双引号及嵌套 metadata rawEntries', () {
      final doc = SkillMdDocument.parse(
        '\uFEFF---\n'
        'name: quoted-skill\n'
        'description: "包含 \\"引号\\" 的描述"\n'
        'alwaysApply: false\n'
        'metadata:\n'
        '  author: ken\n'
        '  version: "1.0"\n'
        '---\n\n'
        '# Quoted\n',
      );
      expect(doc.name, 'quoted-skill');
      expect(doc.description, '包含 "引号" 的描述');
      expect(doc.alwaysApply, isFalse);
      expect(doc.rawEntries['metadata'], contains('author: ken'));
      expect(doc.rawEntries['metadata'], contains('version: "1.0"'));
    });
  });

  group('CursorToCodexSkillConverter', () {
    late Directory temp;

    setUp(() async {
      temp = await Directory.systemTemp.createTemp('skill_convert_');
    });

    tearDown(() async {
      if (await temp.exists()) {
        await temp.delete(recursive: true);
      }
    });

    test('批量复制并生成 openai.yaml', () async {
      final cursor = Directory(p.join(temp.path, 'cursor'));
      final codex = Directory(p.join(temp.path, 'codex'));
      final pack = Directory(p.join(cursor.path, 'daily-report'));
      await pack.create(recursive: true);
      await File(p.join(pack.path, 'SKILL.md')).writeAsString('''
---
name: daily-report
description: 根据当天提交生成分层日报并展示预览。用户要求生成或预览今日日报时使用。
---

# 生成工作日报

步骤
''');
      await File(p.join(pack.path, 'notes.txt')).writeAsString('x');

      final converter = const CursorToCodexSkillConverter();
      final converted = await converter.convertAll(
        cursorSkillsDir: cursor.path,
        codexSkillsDir: codex.path,
      );

      expect(converted.items, hasLength(1));
      expect(converted.items.single.packageName, 'daily-report');
      expect(
        await File(p.join(codex.path, 'daily-report', 'SKILL.md')).exists(),
        isTrue,
      );
      expect(
        await File(p.join(codex.path, 'daily-report', 'notes.txt')).exists(),
        isTrue,
      );

      final yaml = await File(
        p.join(codex.path, 'daily-report', 'agents', 'openai.yaml'),
      ).readAsString();
      expect(yaml, contains('display_name: "生成工作日报"'));
      expect(yaml, contains(r'default_prompt: "Use $daily-report'));
      expect(yaml, contains('allow_implicit_invocation: true'));
      expect(_shortDescriptionOf(yaml), isNot(equals('>-')));
      expect(
        _shortDescriptionOf(yaml).length,
        inInclusiveRange(
          CursorToCodexSkillConverter.shortDescriptionMin,
          CursorToCodexSkillConverter.shortDescriptionMax,
        ),
      );
    });

    test('包内多余文件与多余包会按 Cursor 删除', () async {
      final cursor = Directory(p.join(temp.path, 'cursor-mirror'));
      final codex = Directory(p.join(temp.path, 'codex-mirror'));
      final pack = Directory(p.join(cursor.path, 'daily-report'));
      await Directory(p.join(pack.path, 'scripts')).create(recursive: true);
      await File(p.join(pack.path, 'SKILL.md')).writeAsString('# 日报\n');
      await File(p.join(pack.path, 'scripts', 'report.py')).writeAsString('x');

      final stalePack = Directory(p.join(codex.path, 'old-skill'));
      await stalePack.create(recursive: true);
      await File(p.join(stalePack.path, 'SKILL.md')).writeAsString('# old\n');
      final live = Directory(p.join(codex.path, 'daily-report', 'scripts'));
      await live.create(recursive: true);
      await File(p.join(live.path, 'report.py')).writeAsString('old');
      await File(p.join(live.path, 'gone.py')).writeAsString('stale');

      final converted = await const CursorToCodexSkillConverter().convertAll(
        cursorSkillsDir: cursor.path,
        codexSkillsDir: codex.path,
      );

      expect(converted.removedPackages, 0);
      expect(await Directory(stalePack.path).exists(), isTrue);
      expect(
        await File(
          p.join(codex.path, 'daily-report', 'scripts', 'report.py'),
        ).exists(),
        isTrue,
      );
      expect(
        await File(
          p.join(codex.path, 'daily-report', 'scripts', 'gone.py'),
        ).exists(),
        isFalse,
      );
      expect(
        await File(
          p.join(codex.path, 'daily-report', 'agents', 'openai.yaml'),
        ).exists(),
        isTrue,
      );
    });

    test('首次转换时映射 disable-model-invocation', () async {
      final cursor = Directory(p.join(temp.path, 'cursor-disable'));
      final codex = Directory(p.join(temp.path, 'codex-disable'));
      final pack = Directory(p.join(cursor.path, 'gated-skill'));
      await pack.create(recursive: true);
      await File(p.join(pack.path, 'SKILL.md')).writeAsString('''
---
name: gated-skill
description: 仅显式调用
disable-model-invocation: true
---

# 需显式调用
''');

      await const CursorToCodexSkillConverter().convertAll(
        cursorSkillsDir: cursor.path,
        codexSkillsDir: codex.path,
      );

      final yaml = await File(
        p.join(codex.path, 'gated-skill', 'agents', 'openai.yaml'),
      ).readAsString();
      expect(yaml, contains('allow_implicit_invocation: false'));
    });

    test('以 Cursor 为准覆盖已有 allow_implicit_invocation', () async {
      final cursor = Directory(p.join(temp.path, 'cursor2'));
      final codex = Directory(p.join(temp.path, 'codex2'));
      final pack = Directory(p.join(cursor.path, 'demo'));
      await pack.create(recursive: true);
      await File(p.join(pack.path, 'SKILL.md')).writeAsString('''
---
name: demo
description: 演示技能
disable-model-invocation: true
---

# 演示
''');
      final existing = File(
        p.join(codex.path, 'demo', 'agents', 'openai.yaml'),
      );
      await existing.parent.create(recursive: true);
      await existing.writeAsString('''
interface:
  display_name: "旧"
policy:
  allow_implicit_invocation: true
''');

      await const CursorToCodexSkillConverter().convertAll(
        cursorSkillsDir: cursor.path,
        codexSkillsDir: codex.path,
      );

      final yaml = await existing.readAsString();
      expect(yaml, contains('allow_implicit_invocation: false'));
      expect(yaml, contains('display_name: "演示"'));
    });

    test('折行 description 生成合法 short_description 且禁止隐式调用', () async {
      final cursor = Directory(p.join(temp.path, 'cursor-fold'));
      final codex = Directory(p.join(temp.path, 'codex-fold'));
      final pack = Directory(p.join(cursor.path, 'kanban-complete-tasks'));
      await pack.create(recursive: true);
      await File(p.join(pack.path, 'SKILL.md')).writeAsString('''
---
name: kanban-complete-tasks
description: >-
  完成看板最新一张卡：自动区分咨询、实施与返工，提交 Git 后送交人工确认，不推送。
  支持直接输入项目名或 name:<项目名或id>；无参数时使用看板当前打开的项目。
disable-model-invocation: true
---

# 看板：做最新一条
''');

      await const CursorToCodexSkillConverter().convertAll(
        cursorSkillsDir: cursor.path,
        codexSkillsDir: codex.path,
      );

      final yaml = await File(
        p.join(codex.path, 'kanban-complete-tasks', 'agents', 'openai.yaml'),
      ).readAsString();
      final short = _shortDescriptionOf(yaml);
      expect(short, isNot(equals('>-')));
      expect(short, contains('完成看板'));
      expect(
        short.length,
        inInclusiveRange(
          CursorToCodexSkillConverter.shortDescriptionMin,
          CursorToCodexSkillConverter.shortDescriptionMax,
        ),
      );
      expect(yaml, contains('allow_implicit_invocation: false'));
      expect(yaml, contains(r'default_prompt: "Use $kanban-complete-tasks'));
    });

    test('removes multiline Use when guidance from short_description', () {
      final document = SkillMdDocument.parse('''
---
name: report-builder
description: |
  Builds reports.
  Use when a user requests daily or weekly reports.
  The skill also collects commits from Git.
---

# Report Builder
''');

      final yaml = CursorToCodexSkillConverter.buildOpenAiYaml(
        packageName: 'report-builder',
        document: document,
      );
      final short = _shortDescriptionOf(yaml);

      expect(short, startsWith('Builds reports'));
      expect(short, isNot(contains('Use when')));
      expect(
        short.length,
        inInclusiveRange(
          CursorToCodexSkillConverter.shortDescriptionMin,
          CursorToCodexSkillConverter.shortDescriptionMax,
        ),
      );
    });

    test('中文短描述用中文补全且不二次转义', () {
      final doc = SkillMdDocument.parse('''
---
name: pr-helper
description: "编写 PR 正文"
---

# 编写 PR
''');
      final yaml = CursorToCodexSkillConverter.buildOpenAiYaml(
        packageName: 'pr-helper',
        document: doc,
      );
      final short = _shortDescriptionOf(yaml);
      expect(short, startsWith('编写 PR 正文'));
      expect(short, isNot(contains('For related tasks')));
      expect(
        short.length,
        inInclusiveRange(
          CursorToCodexSkillConverter.shortDescriptionMin,
          CursorToCodexSkillConverter.shortDescriptionMax,
        ),
      );
    });

    test('保留源目录手写 agents/openai.yaml 并同步 allow_implicit_invocation', () async {
      final cursor = Directory(p.join(temp.path, 'cursor-handcrafted'));
      final codex = Directory(p.join(temp.path, 'codex-handcrafted'));
      final pack = Directory(p.join(cursor.path, 'art-demo'));
      await Directory(p.join(pack.path, 'agents')).create(recursive: true);
      await File(p.join(pack.path, 'SKILL.md')).writeAsString('''
---
name: art-demo
description: 很长的描述会被默认生成器截断
disable-model-invocation: true
---

# Art Demo
''');
      await File(p.join(pack.path, 'agents', 'openai.yaml')).writeAsString('''
interface:
  display_name: "手写标题"
  short_description: "保留完整手写短描述不被截断"
  default_prompt: "Use \$art-demo custom prompt"

policy:
  allow_implicit_invocation: true
''');

      await const CursorToCodexSkillConverter().convertAll(
        cursorSkillsDir: cursor.path,
        codexSkillsDir: codex.path,
      );

      final yaml = await File(
        p.join(codex.path, 'art-demo', 'agents', 'openai.yaml'),
      ).readAsString();
      expect(yaml, contains('display_name: "手写标题"'));
      expect(yaml, contains('short_description: "保留完整手写短描述不被截断"'));
      expect(yaml, contains(r'default_prompt: "Use $art-demo custom prompt"'));
      expect(yaml, contains('allow_implicit_invocation: false'));
      expect(yaml, isNot(contains('allow_implicit_invocation: true')));
    });

    test('syncPolicyInOpenAiYaml 正确处理行尾注释、重复键、policy: {} 与 BOM', () {
      const commented = '\uFEFFinterface:\r\n  display_name: "Demo"\r\n\r\npolicy:\r\n  allow_implicit_invocation: true # manual\r\n  allow_implicit_invocation: true\r\n';
      final syncedCommented = CursorToCodexSkillConverter.syncPolicyInOpenAiYaml(commented, false);
      expect(syncedCommented.startsWith('\uFEFF'), isFalse);
      expect(syncedCommented, contains('allow_implicit_invocation: false # manual'));
      expect(RegExp('allow_implicit_invocation:').allMatches(syncedCommented), hasLength(1));

      const emptyPolicy = 'interface:\n  display_name: "Demo"\n\npolicy: {} # placeholder\n';
      final syncedEmpty = CursorToCodexSkillConverter.syncPolicyInOpenAiYaml(emptyPolicy, false);
      expect(syncedEmpty, contains('policy: # placeholder\n  allow_implicit_invocation: false\n'));
      expect(RegExp(r'^policy:', multiLine: true).allMatches(syncedEmpty), hasLength(1));
    });
  });

  group('CursorToCodexAgentsConverter', () {
    late Directory temp;

    setUp(() async {
      temp = await Directory.systemTemp.createTemp('agents_convert_');
    });

    tearDown(() async {
      if (await temp.exists()) {
        await temp.delete(recursive: true);
      }
    });

    test('writes mdc files into AGENTS.md', () async {
      final rules = Directory(p.join(temp.path, 'rules'));
      await Directory(p.join(rules.path, 'common')).create(recursive: true);
      await File(p.join(rules.path, 'common', 'language.mdc')).writeAsString('''
---
alwaysApply: true
---
# Language
- MUST reply in English.
''');
      await File(p.join(rules.path, 'common', 'paths.mdc')).writeAsString('''
---
description: Path rules
alwaysApply: true
---
# Local path rules
- Use environment variables.
''');

      final out = p.join(temp.path, 'AGENTS.md');
      final items = await const CursorToCodexAgentsConverter().convertAll(
        cursorRulesDir: rules.path,
        agentsMdPath: out,
      );

      expect(items, hasLength(2));
      final text = await File(out).readAsString();
      expect(text, contains(CursorRuleMarkdown.rulesBegin));
      expect(text, contains(CursorRuleMarkdown.rulesEnd));
      expect(text, contains(CursorToCodexAgentsConverter.managedHeader));
      expect(text, contains(CursorToCodexAgentsConverter.managedPreamble));
      expect(text, contains('## Language'));
      expect(text, contains('## Local path rules'));
      expect(text, contains('MUST reply in English.'));
      expect(text, isNot(contains('alwaysApply')));
    });

    test('preserves user custom content and upgrades legacy markerless AGENTS.md', () async {
      final rules = Directory(p.join(temp.path, 'rules'))..createSync();
      await File(p.join(rules.path, 'global.md')).writeAsString('# Rule\n\nFollow me.\n');

      final customOut = p.join(temp.path, 'CUSTOM_AGENTS.md');
      await File(customOut).writeAsString('# User Custom\n\nKeep this section.\n');
      await const CursorToCodexAgentsConverter().convertAll(
        cursorRulesDir: rules.path,
        agentsMdPath: customOut,
      );
      final customText = await File(customOut).readAsString();
      expect(customText, contains('# User Custom'));
      expect(customText, contains('Keep this section.'));
      expect(customText, contains('Follow me.'));
      expect(customText, contains(CursorRuleMarkdown.rulesBegin));

      final legacyOut = p.join(temp.path, 'LEGACY_AGENTS.md');
      await File(legacyOut).writeAsString(
        '${CursorToCodexAgentsConverter.managedHeader}\n\n'
        '${CursorToCodexAgentsConverter.managedPreamble}\n\n'
        '## Old\n\nOld body.\n',
      );
      await const CursorToCodexAgentsConverter().convertAll(
        cursorRulesDir: rules.path,
        agentsMdPath: legacyOut,
      );
      final legacyText = await File(legacyOut).readAsString();
      expect(legacyText, contains(CursorRuleMarkdown.rulesBegin));
      expect(legacyText, isNot(contains('Old body.')));
      expect(legacyText, contains('Follow me.'));
    });

    test('支持 .md、跳过 alwaysApply: false 并去重一级标题', () async {
      final rules = Directory(p.join(temp.path, 'rules'));
      await rules.create(recursive: true);
      await File(p.join(rules.path, 'global.md')).writeAsString('''
---
alwaysApply: true
---
# 全局规则

不要硬编码路径。
''');
      await File(p.join(rules.path, 'conditional.mdc')).writeAsString('''
---
description: Conditional only
alwaysApply: false
---
# Conditional

Should not be injected globally.
''');

      final out = p.join(temp.path, 'AGENTS.md');
      final items = await const CursorToCodexAgentsConverter().convertAll(
        cursorRulesDir: rules.path,
        agentsMdPath: out,
      );

      expect(items, hasLength(1));
      final text = await File(out).readAsString();
      expect(text, contains('## 全局规则'));
      expect(text, isNot(contains('## 全局规则\n\n# 全局规则')));
      expect(text, isNot(contains('\n# 全局规则\n')));
      expect(text, isNot(contains('Should not be injected globally.')));
    });
  });
}

String _shortDescriptionOf(String yaml) {
  final match = RegExp(
    r'short_description:\s*"((?:\\.|[^"\\])*)"',
  ).firstMatch(yaml);
  expect(match, isNotNull, reason: 'openai.yaml is missing short_description');
  return match!.group(1)!.replaceAll(r'\"', '"').replaceAll(r'\\', r'\');
}

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mcp_hub/common/agent_platforms.dart';
import 'package:mcp_hub/features/skill_sync/skill_folder_copy.dart';
import 'package:mcp_hub/features/skill_sync/agent_resource_kind.dart';
import 'package:mcp_hub/features/skill_sync/skill_target.dart';
import 'package:path/path.dart' as p;

void main() {
  group('SkillTarget', () {
    test('tryParse', () {
      expect(AgentPlatformDefinition.tryParse('cursor'), SkillTarget.cursor);
      expect(AgentPlatformDefinition.tryParse('CODEX'), SkillTarget.codex);
      expect(
        AgentPlatformDefinition.tryParse('open_code'),
        SkillTarget.openCode,
      );
      expect(AgentPlatformDefinition.tryParse('all'), isNull);
      expect(
        AgentPlatforms.skillConversionTargets.map((p) => p.id),
        contains(SkillTarget.openCode),
      );
      expect(SkillTarget.openCode.hasConfirmedConversionFormat, isTrue);
      expect(SkillTarget.openCode.conversionBlockReason, isNull);
    });
  });

  group('AgentResourceKind', () {
    test('uses stable remote folder names', () {
      expect(AgentResourceKind.skill.wireName, 'skills');
      expect(AgentResourceKind.command.wireName, 'commands');
      expect(AgentResourceKind.rule.wireName, 'rules');
      expect(AgentResourceKind.hook.wireName, 'hooks');
    });

    test('WebDAV 仅 Antigravity（不含 Command）；其余靠本机转换', () {
      for (final resource in AgentResourceKind.values) {
        final expectedAgy = resource != AgentResourceKind.command;
        expect(resource.supportsWebDav(SkillTarget.antigravity), expectedAgy);
        expect(resource.supportsWebDav(SkillTarget.cursor), isFalse);
        expect(resource.supportsWebDav(SkillTarget.codex), isFalse);
        expect(
          resource.webDavTargets.toList(),
          expectedAgy ? [SkillTarget.antigravity] : const <SkillTarget>[],
        );
        expect(
          resource.supportedTargets.toList(),
          expectedAgy ? [SkillTarget.antigravity] : const <SkillTarget>[],
        );
      }
      expect(AgentResourceKind.skill.canConvertToCodex, isTrue);
      expect(AgentResourceKind.rule.canConvertToCodex, isTrue);
      expect(AgentResourceKind.hook.canConvertToCodex, isTrue);
      expect(AgentResourceKind.command.canConvertToCodex, isFalse);
      expect(AgentResourceKind.skill.canConvertToCursor, isTrue);
      expect(AgentResourceKind.rule.canConvertToCursor, isTrue);
      expect(AgentResourceKind.hook.canConvertToCursor, isTrue);
      expect(
        AgentResourceKind.hook.canConvertTo(SkillTarget.openCode),
        isFalse,
      );
      expect(
        AgentResourceKind.hook.supportsLocalPath(SkillTarget.openCode),
        isFalse,
      );
      expect(
        AgentResourceKind.command.supportsLocalPath(SkillTarget.codex),
        isFalse,
      );
      expect(
        AgentResourceKind.skill.supportsLocalPath(SkillTarget.codex),
        isTrue,
      );
      expect(
        AgentResourceKind.skill.supportsLocalPath(SkillTarget.openCode),
        isTrue,
      );
    });
  });

  group('SkillFolderCopy', () {
    late Directory temp;

    setUp(() async {
      temp = await Directory.systemTemp.createTemp('skill_folder_copy_');
    });

    tearDown(() async {
      if (await temp.exists()) {
        await temp.delete(recursive: true);
      }
    });

    test('复制内容并跳过点开头目录', () async {
      final source = Directory(p.join(temp.path, 'src'));
      final target = Directory(p.join(temp.path, 'dst'));
      await source.create(recursive: true);

      final skillDir = Directory(p.join(source.path, 'demo-skill'));
      await skillDir.create();
      await File(p.join(skillDir.path, 'SKILL.md')).writeAsString('# demo\n');
      await File(p.join(skillDir.path, 'notes.txt')).writeAsString('x');

      final hidden = Directory(p.join(source.path, '.system'));
      await hidden.create();
      await File(p.join(hidden.path, 'secret')).writeAsString('no');

      final copy = const SkillFolderCopy();
      final result = await copy.copyContents(
        sourceDir: source.path,
        targetDir: target.path,
      );

      expect(result.copiedFiles, 2);
      expect(
        await File(p.join(target.path, 'demo-skill', 'SKILL.md')).exists(),
        isTrue,
      );
      expect(await Directory(p.join(target.path, '.system')).exists(), isFalse);
      expect(await copy.countSkillPackages(target.path), 1);
    });

    test('全量镜像会删除目标多余项并保留点开头目录', () async {
      final source = Directory(p.join(temp.path, 'src'));
      final target = Directory(p.join(temp.path, 'dst'));
      await source.create(recursive: true);
      await target.create(recursive: true);

      final keep = Directory(p.join(source.path, 'keep-skill'));
      await keep.create();
      await File(p.join(keep.path, 'SKILL.md')).writeAsString('# keep\n');

      final stale = Directory(p.join(target.path, 'stale-skill'));
      await stale.create();
      await File(p.join(stale.path, 'SKILL.md')).writeAsString('# stale\n');

      final hidden = Directory(p.join(target.path, '.system'));
      await hidden.create();
      await File(p.join(hidden.path, 'secret')).writeAsString('keep');

      final copy = const SkillFolderCopy();
      final result = await copy.mirrorContents(
        sourceDir: source.path,
        targetDir: target.path,
      );

      expect(result.copiedFiles, 1);
      expect(result.deletedEntries, 1);
      expect(
        await Directory(p.join(target.path, 'keep-skill')).exists(),
        isTrue,
      );
      expect(
        await Directory(p.join(target.path, 'stale-skill')).exists(),
        isFalse,
      );
      expect(await Directory(p.join(target.path, '.system')).exists(), isTrue);
      expect(await copy.countSkillPackages(target.path), 1);
    });

    test('preserveNames 不会删除本层保留名', () async {
      final source = Directory(p.join(temp.path, 'src'));
      final target = Directory(p.join(temp.path, 'dst'));
      await source.create(recursive: true);
      await File(p.join(source.path, 'SKILL.md')).writeAsString('# keep\n');
      await Directory(p.join(target.path, 'agents')).create(recursive: true);
      await File(
        p.join(target.path, 'agents', 'openai.yaml'),
      ).writeAsString('old');
      await File(p.join(target.path, 'gone.txt')).writeAsString('x');

      await const SkillFolderCopy().mirrorContents(
        sourceDir: source.path,
        targetDir: target.path,
        preserveNames: const {'agents'},
      );

      expect(await File(p.join(target.path, 'SKILL.md')).exists(), isTrue);
      expect(
        await File(p.join(target.path, 'agents', 'openai.yaml')).exists(),
        isTrue,
      );
      expect(await File(p.join(target.path, 'gone.txt')).exists(), isFalse);
    });

    test('目标路径存在同名目录冲突时仍可安全覆盖文件并继续清理多余项', () async {
      final source = Directory(p.join(temp.path, 'src'));
      final target = Directory(p.join(temp.path, 'dst'));
      await source.create(recursive: true);
      await target.create(recursive: true);

      final srcSkill = Directory(p.join(source.path, 'demo-skill'));
      await srcSkill.create(recursive: true);
      await File(p.join(srcSkill.path, 'SKILL.md')).writeAsString('# ok\n');
      await File(p.join(srcSkill.path, 'icon.svg')).writeAsString('<svg/>');

      // Simulate destination path collision where icon.svg is a directory on disk.
      await Directory(
        p.join(target.path, 'demo-skill', 'icon.svg'),
      ).create(recursive: true);
      await File(
        p.join(target.path, 'demo-skill', 'icon.svg', 'stale.txt'),
      ).writeAsString('old');
      await Directory(p.join(target.path, 'stale-skill')).create(recursive: true);
      await File(
        p.join(target.path, 'stale-skill', 'SKILL.md'),
      ).writeAsString('# stale\n');

      final res = await const SkillFolderCopy().mirrorContents(
        sourceDir: source.path,
        targetDir: target.path,
      );

      expect(res.copiedFiles, 2);
      expect(res.deletedEntries, 1);
      expect(
        await File(p.join(target.path, 'demo-skill', 'icon.svg')).readAsString(),
        '<svg/>',
      );
      expect(
        await Directory(p.join(target.path, 'stale-skill')).exists(),
        isFalse,
      );
    });

    test('mirrorContents 跳过字节一致的文件避免触发无意义写入，并清理多层多余目录', () async {
      final source = Directory(p.join(temp.path, 'src'));
      final target = Directory(p.join(temp.path, 'dst'));
      await source.create(recursive: true);
      await target.create(recursive: true);

      final srcFile = File(p.join(source.path, 'demo-skill', 'SKILL.md'));
      await srcFile.parent.create(recursive: true);
      await srcFile.writeAsString('# same\n');

      final dstFile = File(p.join(target.path, 'demo-skill', 'SKILL.md'));
      await dstFile.parent.create(recursive: true);
      await dstFile.writeAsString('# same\n');
      final fixedTime = DateTime.utc(2025, 1, 2, 3, 4, 5);
      await dstFile.setLastModified(fixedTime);

      final nestedStale = File(
        p.join(target.path, 'stale-vendor', 'sub', 'deep.txt'),
      );
      await nestedStale.parent.create(recursive: true);
      await nestedStale.writeAsString('old');

      final res = await const SkillFolderCopy().mirrorContents(
        sourceDir: source.path,
        targetDir: target.path,
      );

      expect(res.copiedFiles, 1);
      expect(res.unchangedFiles, 1);
      expect(res.deletedEntries, 1);
      expect((await dstFile.lastModified()).toUtc(), fixedTime);
      expect(
        await Directory(p.join(target.path, 'stale-vendor')).exists(),
        isFalse,
      );
    });

    test('源目录不存在时抛错', () async {
      final copy = const SkillFolderCopy();
      expect(
        () => copy.copyContents(
          sourceDir: p.join(temp.path, 'missing'),
          targetDir: p.join(temp.path, 'out'),
        ),
        throwsStateError,
      );
    });
  });
}

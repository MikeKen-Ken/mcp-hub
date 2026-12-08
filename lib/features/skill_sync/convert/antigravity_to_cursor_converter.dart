import 'dart:io';

import 'package:path/path.dart' as p;

import '../skill_folder_copy.dart';
import 'cursor_rule_markdown.dart';
import 'managed_skills_manifest.dart';

/// Antigravity → Cursor Skill 转换结果。
class CursorSkillsConvertResult {
  const CursorSkillsConvertResult({
    required this.packages,
    required this.copiedFiles,
    required this.deletedEntries,
    this.removedPackages = 0,
    this.errors = const [],
  });

  final int packages;
  final int copiedFiles;
  final int deletedEntries;
  final int removedPackages;
  final List<String> errors;
}

/// 将 Antigravity 主源的 Skill（`~/.gemini/config/skills`）和 Rule（`~/.gemini/GEMINI.md`）
/// 向下同步到 Cursor（`~/.cursor/skills` 与 `~/.cursor/rules/common/gemini-sync.mdc`）。
class AntigravityToCursorConverter {
  const AntigravityToCursorConverter({
    this.folderCopy = const SkillFolderCopy(),
    this.managedManifest = const ManagedSkillsManifest(),
  });

  static const managedScope = 'cursor-skills';
  static const syncedRuleRelativePath = 'common/gemini-sync.mdc';

  final SkillFolderCopy folderCopy;
  final ManagedSkillsManifest managedManifest;

  Future<CursorSkillsConvertResult> convertSkills({
    required String sourceDir,
    required String targetDir,
  }) async {
    final source = Directory(sourceDir);
    if (!await source.exists()) {
      return const CursorSkillsConvertResult(
        packages: 0,
        copiedFiles: 0,
        deletedEntries: 0,
      );
    }
    await Directory(targetDir).create(recursive: true);

    var packages = 0;
    var copiedFiles = 0;
    var deletedEntries = 0;
    final errors = <String>[];
    final writtenNames = <String>{};
    final failedNames = <String>{};
    await for (final entity in source.list(followLinks: false)) {
      if (entity is! Directory || p.basename(entity.path).startsWith('.')) {
        continue;
      }
      if (!await File(p.join(entity.path, 'SKILL.md')).exists()) continue;
      final name = p.basename(entity.path);
      try {
        final mirrored = await folderCopy.mirrorContents(
          sourceDir: entity.path,
          targetDir: p.join(targetDir, name),
        );
        writtenNames.add(name);
        packages += 1;
        copiedFiles += mirrored.copiedFiles;
        deletedEntries += mirrored.deletedEntries;
      } catch (error) {
        failedNames.add(name);
        errors.add('$name: $error');
      }
    }
    final removedPackages = await managedManifest.syncAndPrune(
      targetDir: targetDir,
      scope: managedScope,
      currentManagedNames: writtenNames,
      failedNames: failedNames,
    );
    return CursorSkillsConvertResult(
      packages: packages,
      copiedFiles: copiedFiles,
      deletedEntries: deletedEntries,
      removedPackages: removedPackages,
      errors: errors,
    );
  }

  /// 将主源 Rule（`~/.gemini/GEMINI.md` 或目录）写入 `<cursorRulesDir>/common/gemini-sync.mdc`。
  Future<int> convertRules({
    required String sourcePath,
    required String cursorRulesDir,
  }) async {
    final rules = await CursorRuleMarkdown.loadGlobalRules(sourcePath);
    final outFile = File(p.join(cursorRulesDir, 'common', 'gemini-sync.mdc'));
    if (rules.isEmpty) {
      if (await outFile.exists()) {
        await outFile.delete();
      }
      return 0;
    }

    final firstDesc = rules.first.heading.replaceAll('"', '\\"');
    final buf = StringBuffer()
      ..writeln('---')
      ..writeln('description: "$firstDesc (synced from Antigravity GEMINI.md)"')
      ..writeln('alwaysApply: true')
      ..writeln('---');
    for (final r in rules) {
      buf
        ..writeln()
        ..writeln('# ${r.heading}')
        ..writeln()
        ..writeln(r.body);
    }
    await outFile.parent.create(recursive: true);
    await outFile.writeAsString('${buf.toString().trimRight()}\n');
    return rules.length;
  }
}

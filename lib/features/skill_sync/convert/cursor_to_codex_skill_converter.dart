import 'dart:io';

import 'package:path/path.dart' as p;

import '../../../common/resilient_file_ops.dart';
import '../skill_folder_copy.dart';
import 'managed_skills_manifest.dart';
import 'skill_md_document.dart';

/// 单个 Skill 包 Cursor → Codex 的转换结果。
class CodexSkillConvertItem {
  const CodexSkillConvertItem({
    required this.packageName,
    required this.targetDir,
    required this.copiedFiles,
    required this.deletedEntries,
    required this.wroteOpenAiYaml,
  });

  final String packageName;
  final String targetDir;
  final int copiedFiles;
  final int deletedEntries;
  final bool wroteOpenAiYaml;
}

/// 批量转换结果（含删除的多余包）。
class CodexSkillConvertAllResult {
  const CodexSkillConvertAllResult({
    required this.items,
    this.removedPackages = 0,
    this.errors = const [],
  });

  final List<CodexSkillConvertItem> items;
  final int removedPackages;
  final List<String> errors;
}

/// 批量把 Cursor Skill 目录转换成 Codex 可接受的包格式并复制过去。
///
/// Cursor / Codex 都使用含 `SKILL.md` 的子目录；Codex 额外需要
/// `agents/openai.yaml`（界面名、短描述、默认提示、是否允许隐式调用）。
class CursorToCodexSkillConverter {
  const CursorToCodexSkillConverter({
    this.folderCopy = const SkillFolderCopy(),
    this.managedManifest = const ManagedSkillsManifest(),
  });

  static const managedScope = 'codex-skills';

  final SkillFolderCopy folderCopy;
  final ManagedSkillsManifest managedManifest;

  /// 批量转换 [cursorSkillsDir] 下全部 Skill 包到 [codexSkillsDir]。
  ///
  /// 每个包全量镜像（含 `scripts/`、`references/` 等），再写入 `agents/openai.yaml`；
  /// 目标侧已不在 Cursor 中的包与多余文件会删除。
  Future<CodexSkillConvertAllResult> convertAll({
    required String cursorSkillsDir,
    required String codexSkillsDir,
  }) async {
    final sourceRoot = Directory(cursorSkillsDir);
    if (!await sourceRoot.exists()) {
      throw StateError(
        'Cursor Skill directory does not exist: $cursorSkillsDir',
      );
    }

    await Directory(codexSkillsDir).create(recursive: true);

    final items = <CodexSkillConvertItem>[];
    final errors = <String>[];
    final writtenNames = <String>{};
    final failedNames = <String>{};
    await for (final entity in sourceRoot.list(followLinks: false)) {
      if (entity is! Directory) continue;
      final name = p.basename(entity.path);
      if (name.startsWith('.')) continue;

      final skillMd = File(p.join(entity.path, 'SKILL.md'));
      if (!await skillMd.exists()) continue;

      try {
        items.add(
          await convertOne(
            cursorSkillDir: entity.path,
            codexSkillsDir: codexSkillsDir,
          ),
        );
        writtenNames.add(name);
      } catch (error) {
        failedNames.add(name);
        errors.add('$name: $error');
      }
    }

    items.sort((a, b) => a.packageName.compareTo(b.packageName));
    final removedPackages = await managedManifest.syncAndPrune(
      targetDir: codexSkillsDir,
      scope: managedScope,
      currentManagedNames: writtenNames,
      failedNames: failedNames,
    );
    return CodexSkillConvertAllResult(
      items: items,
      removedPackages: removedPackages,
      errors: errors,
    );
  }

  /// 转换单个 Skill 包。
  Future<CodexSkillConvertItem> convertOne({
    required String cursorSkillDir,
    required String codexSkillsDir,
  }) async {
    final packageName = skillPackageNameFromPath(cursorSkillDir);
    final targetDir = p.join(codexSkillsDir, packageName);

    final copy = await folderCopy.mirrorContents(
      sourceDir: cursorSkillDir,
      targetDir: targetDir,
      preserveNames: const {'agents'},
    );

    final skillMdPath = p.join(targetDir, 'SKILL.md');
    final doc = await SkillMdDocument.parseFile(skillMdPath);
    // 保留源目录手写的 agents/openai.yaml 元数据，但始终以 SKILL.md 同步 allow_implicit_invocation。
    final allowImplicit = doc.allowImplicitInvocationFromFrontmatter ?? true;
    final srcYamlFile = File(p.join(cursorSkillDir, 'agents', 'openai.yaml'));
    final srcYamlRaw = await srcYamlFile.exists()
        ? (await srcYamlFile.readAsString())
        : '';
    final yaml = srcYamlRaw.trim().isNotEmpty
        ? syncPolicyInOpenAiYaml(srcYamlRaw, allowImplicit)
        : buildOpenAiYaml(
            packageName: packageName,
            document: doc,
            allowImplicitInvocation: allowImplicit,
          );

    final yamlPath = p.join(targetDir, 'agents', 'openai.yaml');
    await ResilientFileOps.writeStringIfChanged(File(yamlPath), yaml);

    return CodexSkillConvertItem(
      packageName: packageName,
      targetDir: targetDir,
      copiedFiles: copy.copiedFiles,
      deletedEntries: copy.deletedEntries,
      wroteOpenAiYaml: true,
    );
  }

  /// 保留源 `agents/openai.yaml` 的 `interface` 字段，仅把 `policy.allow_implicit_invocation` 同步为期望值。
  static String syncPolicyInOpenAiYaml(String rawYaml, bool allowImplicit) {
    var normalized = rawYaml.replaceAll('\r\n', '\n').trimRight();
    if (normalized.startsWith('\uFEFF')) {
      normalized = normalized.substring(1);
    }
    final allowPattern = RegExp(
      r'^([ \t]*allow_implicit_invocation:[ \t]*)[^\n]*?([ \t]+#.*)?$',
      multiLine: true,
    );
    if (allowPattern.hasMatch(normalized)) {
      var replacedFirst = false;
      final updatedLines = <String>[];
      for (final line in normalized.split('\n')) {
        final m = allowPattern.firstMatch(line);
        if (m != null && line.trimLeft().startsWith('allow_implicit_invocation:')) {
          if (!replacedFirst) {
            replacedFirst = true;
            updatedLines.add('${m[1]}$allowImplicit${m[2] ?? ''}');
          }
        } else {
          updatedLines.add(line);
        }
      }
      return '${updatedLines.join('\n')}\n';
    }
    final policyPattern = RegExp(
      r'^([ \t]*)policy:[ \t]*(?:\{\})?([ \t]+#.*)?$',
      multiLine: true,
    );
    if (policyPattern.hasMatch(normalized)) {
      final updated = normalized.replaceFirstMapped(
        policyPattern,
        (m) => '${m[1]}policy:${m[2] ?? ''}\n${m[1]}  allow_implicit_invocation: $allowImplicit',
      );
      return '$updated\n';
    }
    return '$normalized\n\npolicy:\n  allow_implicit_invocation: $allowImplicit\n';
  }

  /// 生成 Codex `agents/openai.yaml` 内容。
  static String buildOpenAiYaml({
    required String packageName,
    required SkillMdDocument document,
    bool? allowImplicitInvocation,
  }) {
    final displayName = document.title ?? document.name ?? packageName;
    final shortDescription = _shortDescription(
      document.description ?? document.title ?? packageName,
    );
    final defaultPrompt = _defaultPrompt(
      packageName: packageName,
      displayName: displayName,
      description: document.description,
    );
    final allow = allowImplicitInvocation ?? true;

    final buffer = StringBuffer()
      ..writeln('interface:')
      ..writeln('  display_name: ${_yamlQuote(displayName)}')
      ..writeln('  short_description: ${_yamlQuote(shortDescription)}')
      ..writeln('  default_prompt: ${_yamlQuote(defaultPrompt)}')
      ..writeln()
      ..writeln('policy:')
      ..writeln('  allow_implicit_invocation: $allow')
      ..writeln();
    return buffer.toString();
  }

  /// Codex 要求界面短描述 25–64 字。
  static const int shortDescriptionMin = 25;
  static const int shortDescriptionMax = 64;
  static final _blockMarker = RegExp(r'^[>|][+-]?$');

  static String _shortDescription(String raw) {
    final original = raw.trim();
    if (original.isEmpty || _blockMarker.hasMatch(original)) {
      return _fitShortDescription('');
    }
    var cleaned = original.replaceAll(RegExp(r'\s+'), ' ').trim();
    cleaned = cleaned
        .replaceFirst(RegExp(r'[。．\.].*用户要求.*$'), '')
        .replaceFirst(RegExp(r'。用户要求.*$'), '')
        .replaceFirst(RegExp(r'\.\s*Use when.*$', caseSensitive: false), '')
        .trim();
    var first = cleaned;
    final match = RegExp(r'[。．\.！!？?]').firstMatch(cleaned);
    if (match != null && match.start > 0) {
      first = cleaned.substring(0, match.start).trim();
    }
    return _fitShortDescription(first, fallbacks: [cleaned]);
  }

  static String _fitShortDescription(
    String preferred, {
    List<String> fallbacks = const [],
  }) {
    for (final candidate in [preferred, ...fallbacks]) {
      final text = candidate.replaceAll(RegExp(r'\s+'), ' ').trim();
      if (text.isEmpty || _blockMarker.hasMatch(text)) continue;
      if (text.length > shortDescriptionMax) {
        return '${text.substring(0, shortDescriptionMax - 1).trimRight()}…';
      }
      if (text.length >= shortDescriptionMin) return text;
    }

    var grown = preferred.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (grown.isEmpty || _blockMarker.hasMatch(grown)) {
      grown = 'Skill workflow';
    }
    final hasCjk = RegExp(r'[\u4e00-\u9fff]').hasMatch(grown);
    final pad = hasCjk
        ? '，用于自动化执行相关开发与协作工作流任务'
        : '. For related tasks and workflows';
    while (grown.length < shortDescriptionMin) {
      grown += pad;
    }
    if (grown.length > shortDescriptionMax) {
      grown = grown.substring(0, shortDescriptionMax);
    }
    return grown;
  }

  static String _defaultPrompt({
    required String packageName,
    required String displayName,
    String? description,
  }) {
    final hint = displayName.trim().isNotEmpty
        ? displayName.trim()
        : (description?.trim().isNotEmpty == true
              ? _shortDescription(description!)
              : packageName);
    return 'Use \$$packageName to complete: $hint.';
  }

  static String _yamlQuote(String value) {
    final escaped = value.replaceAll(r'\', r'\\').replaceAll('"', r'\"');
    return '"$escaped"';
  }
}

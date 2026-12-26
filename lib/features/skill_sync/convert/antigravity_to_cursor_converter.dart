import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../../../common/resilient_file_ops.dart';
import '../cursor_hooks_bundle.dart';
import '../skill_folder_copy.dart';
import 'cursor_rule_markdown.dart';
import 'hook_target_filter.dart';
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

/// Antigravity → Cursor Hook 转换结果。
class CursorHooksConvertResult {
  const CursorHooksConvertResult({
    required this.copiedFiles,
    required this.convertedHooks,
    this.skippedEvents = const [],
    this.deletedEntries = 0,
  });

  final int copiedFiles;
  final int convertedHooks;
  final List<String> skippedEvents;
  final int deletedEntries;
}

/// 将 Antigravity 主源的 Skill（`~/.gemini/config/skills`）、Rule（`~/.gemini/GEMINI.md`）
/// 与 Hook（`~/.gemini/config/hooks.json` + `hooks/`）向下同步到 Cursor。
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
      await ResilientFileOps.deleteEntityResilient(outFile);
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
    await ResilientFileOps.writeStringIfChanged(
      outFile,
      '${buf.toString().trimRight()}\n',
    );
    return rules.length;
  }

  static const _cursorEventMap = <String, String>{
    'SessionStart': 'sessionStart',
    'SessionEnd': 'sessionEnd',
    'UserPromptSubmit': 'beforeSubmitPrompt',
    'PreToolUse': 'preToolUse',
    'PostToolUse': 'postToolUse',
    'PreCompact': 'preCompact',
    'SubagentStart': 'subagentStart',
    'SubagentStop': 'subagentStop',
    'Stop': 'stop',
  };

  /// 将 Antigravity `hooks.json` 与 `hooks/` 同步转换为 Cursor `version: 1` 格式。
  Future<CursorHooksConvertResult> convertHooks({
    required CursorHooksLayout source,
    required CursorHooksLayout target,
  }) async {
    final SkillFolderCopyResult scripts;
    final srcHooksDir = Directory(source.hooksDirectoryPath);
    if (await srcHooksDir.exists()) {
      scripts = await folderCopy.mirrorContents(
        sourceDir: source.hooksDirectoryPath,
        targetDir: target.hooksDirectoryPath,
      );
    } else {
      scripts = SkillFolderCopyResult(
        copiedFiles: 0,
        copiedDirs: 0,
        sourcePath: source.hooksDirectoryPath,
        targetPath: target.hooksDirectoryPath,
      );
    }

    final srcJson = File(source.hooksJsonPath);
    final skipped = <String>{};
    var converted = 0;
    final grouped = <String, List<Map<String, Object?>>>{};

    if (await srcJson.exists()) {
      final decoded = jsonDecode(await srcJson.readAsString());
      if (decoded is! Map) {
        throw const FormatException('hooks.json root must be an object');
      }
      final hooksNode = decoded['hooks'];
      if (hooksNode is Map) {
        // 已是 Cursor { "hooks": { "event": [...] } } 结构时直接规范化拷贝。
        for (final entry in hooksNode.entries) {
          final eventName = '${entry.key}';
          final items = entry.value;
          if (items is! List) continue;
          for (final item in items) {
            if (item is! Map) continue;
            final itemMap = Map<String, Object?>.from(
              item.map((k, v) => MapEntry('$k', v)),
            );
            final cmd = itemMap['command']?.toString();
            if (HookTargetFilter.isAntigravityOnlyCommand(cmd)) {
              skipped.add('$eventName(antigravity-only)');
              continue;
            }
            if (cmd != null && cmd.trim().isNotEmpty) {
              itemMap['command'] = _relocateHookCommandForCursor(cmd.trim());
            }
            grouped.putIfAbsent(eventName, () => []).add(itemMap);
            converted += 1;
          }
        }
      } else {
        for (final namedEntry in decoded.entries) {
          final hookName = '${namedEntry.key}';
          final hookCfg = namedEntry.value;
          if (hookCfg is! Map) continue;
          if (hookCfg['enabled'] == false) continue;
          final skipReason = HookTargetFilter.skipReasonForNamedHook(
            hookName: hookName,
            hookConfig: hookCfg,
            target: 'cursor',
          );
          if (skipReason != null) {
            skipped.add(skipReason);
            continue;
          }
          for (final evEntry in hookCfg.entries) {
            final evName = '${evEntry.key}';
            if (evName == 'enabled' ||
                evName == 'antigravityOnly' ||
                evName == 'targets') {
              continue;
            }
            final cursorEvent = _cursorEventMap[evName];
            if (cursorEvent == null) {
              skipped.add(evName);
              continue;
            }
            final items = evEntry.value;
            if (items is! List) continue;
            for (final item in items) {
              if (item is! Map) continue;
              final itemMap = Map<String, dynamic>.from(item);
              final rawMatcher = itemMap['matcher']?.toString().trim() ?? '';
              final mappedMatcher = _mapMatcherForCursor(rawMatcher);
              final rawHandlers = itemMap['hooks'];
              if (rawHandlers is List) {
                for (final h in rawHandlers) {
                  if (h is! Map) continue;
                  final hm = Map<String, dynamic>.from(h);
                  if (HookTargetFilter.isAntigravityOnlyCommand(
                    hm['command']?.toString(),
                  )) {
                    skipped.add('$hookName(antigravity-only)');
                    continue;
                  }
                  final out = _toCursorHookEntry(hm, mappedMatcher);
                  if (out != null) {
                    grouped.putIfAbsent(cursorEvent, () => []).add(out);
                    converted += 1;
                  }
                }
              } else {
                if (HookTargetFilter.isAntigravityOnlyCommand(
                  itemMap['command']?.toString(),
                )) {
                  skipped.add('$hookName(antigravity-only)');
                  continue;
                }
                final out = _toCursorHookEntry(itemMap, mappedMatcher);
                if (out != null) {
                  grouped.putIfAbsent(cursorEvent, () => []).add(out);
                  converted += 1;
                }
              }
            }
          }
        }
      }
    }

    final payload = <String, Object?>{'version': 1, 'hooks': grouped};
    final destJson = File(target.hooksJsonPath);
    await ResilientFileOps.writeStringIfChanged(
      destJson,
      '${const JsonEncoder.withIndent('  ').convert(payload)}\n',
    );

    return CursorHooksConvertResult(
      copiedFiles: scripts.copiedFiles + 1,
      convertedHooks: converted,
      skippedEvents: (skipped.toList()..sort()),
      deletedEntries: scripts.deletedEntries,
    );
  }

  static Map<String, Object?>? _toCursorHookEntry(
    Map<String, dynamic> handler,
    String matcher,
  ) {
    final command = handler['command']?.toString().trim();
    final prompt = handler['prompt']?.toString().trim();
    if ((command == null || command.isEmpty) &&
        (prompt == null || prompt.isEmpty)) {
      return null;
    }
    final out = <String, Object?>{};
    if (command != null && command.isNotEmpty) {
      out['command'] = _relocateHookCommandForCursor(command);
    }
    if (prompt != null && prompt.isNotEmpty) {
      out['prompt'] = prompt;
    }
    final type = handler['type']?.toString().trim();
    if (type != null && type.isNotEmpty && type != 'command') {
      out['type'] = type;
    }
    if (matcher.isNotEmpty) {
      out['matcher'] = matcher;
    }
    final timeout = handler['timeout'];
    if (timeout is num) {
      out['timeout'] = timeout.toInt();
    }
    final failClosed = handler['failClosed'];
    if (failClosed is bool) {
      out['failClosed'] = failClosed;
    }
    return out;
  }

  static String _mapMatcherForCursor(String raw) {
    if (raw.isEmpty || raw == '*') return raw;
    return raw
        .split('|')
        .map((tok) {
          final t = tok.trim();
          if (t == 'run_command') return 'Shell';
          if (t == 'read_file' || t == 'view_file') return 'Read';
          if (t == 'write_file' || t == 'edit_file') return 'Write';
          return t;
        })
        .where((t) => t.isNotEmpty)
        .toSet()
        .join('|');
  }

  static String _relocateHookCommandForCursor(String command) {
    var out = command.replaceAll(r'\', '/');
    for (final prefix in const [
      '%USERPROFILE%/.gemini/config/hooks/',
      '%USERPROFILE%/.cursor/hooks/',
      '%USERPROFILE%/.codex/hooks/',
      '~/.gemini/config/hooks/',
      '~/.cursor/hooks/',
      '~/.codex/hooks/',
      '.gemini/config/hooks/',
      '.codex/hooks/',
      '.cursor/hooks/',
    ]) {
      out = out.replaceAll(prefix, './hooks/');
    }
    return out;
  }
}

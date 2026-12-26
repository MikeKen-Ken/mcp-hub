import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../../../common/resilient_file_ops.dart';
import '../cursor_hooks_bundle.dart';
import '../skill_folder_copy.dart';
import 'hook_target_filter.dart';

/// Cursor Hook 转换到 Codex `hooks.json` + `hooks/` 的结果。
class CodexHooksConvertResult {
  const CodexHooksConvertResult({
    required this.copiedFiles,
    required this.convertedHooks,
    required this.skippedEvents,
    this.deletedEntries = 0,
    this.enabledFeatureFlag = false,
  });

  final int copiedFiles;
  final int convertedHooks;
  final List<String> skippedEvents;
  final int deletedEntries;
  final bool enabledFeatureFlag;
}

/// 把 Cursor 用户级 Hook 转成 Codex 的三层结构（事件 → matcher 组 → handler）。
///
/// Open Code 使用 TypeScript 插件而非 `hooks.json`，本转换器不写入 Open Code。
class CursorToCodexHooksConverter {
  const CursorToCodexHooksConverter({
    this.folderCopy = const SkillFolderCopy(),
    this.bundle = const CursorHooksBundle(),
  });

  final SkillFolderCopy folderCopy;
  final CursorHooksBundle bundle;

  static const _shellEvents = {'beforeShellExecution', 'afterShellExecution'};

  static const _eventMap = <String, String>{
    'sessionStart': 'SessionStart',
    'sessionEnd': 'SessionEnd',
    'preToolUse': 'PreToolUse',
    'postToolUse': 'PostToolUse',
    'postToolUseFailure': 'PostToolUse',
    'beforeShellExecution': 'PreToolUse',
    'afterShellExecution': 'PostToolUse',
    'beforeMCPExecution': 'PreToolUse',
    'afterMCPExecution': 'PostToolUse',
    'beforeReadFile': 'PreToolUse',
    'afterFileEdit': 'PostToolUse',
    'beforeSubmitPrompt': 'UserPromptSubmit',
    'preCompact': 'PreCompact',
    'stop': 'Stop',
    'subagentStart': 'SubagentStart',
    'subagentStop': 'SubagentStop',
  };

  static const _antigravityEventMap = <String, String>{
    'SessionStart': 'SessionStart',
    'SessionEnd': 'SessionEnd',
    'UserPromptSubmit': 'UserPromptSubmit',
    'PreToolUse': 'PreToolUse',
    'PostToolUse': 'PostToolUse',
    'PreCompact': 'PreCompact',
    'SubagentStart': 'SubagentStart',
    'SubagentStop': 'SubagentStop',
    'PermissionRequest': 'PermissionRequest',
    'Stop': 'Stop',
  };

  static const _defaultMatcher = <String, String>{
    'beforeShellExecution': 'Bash',
    'afterShellExecution': 'Bash',
    'beforeReadFile': 'Read',
    'afterFileEdit': 'Write',
  };

  Future<CodexHooksConvertResult> convertAll({
    required CursorHooksLayout cursor,
    required CursorHooksLayout codex,
    String? codexConfigTomlPath,
  }) async {
    final SkillFolderCopyResult scripts;
    final cursorHooksDir = Directory(cursor.hooksDirectoryPath);
    if (await cursorHooksDir.exists()) {
      scripts = await folderCopy.mirrorContents(
        sourceDir: cursor.hooksDirectoryPath,
        targetDir: codex.hooksDirectoryPath,
      );
    } else {
      await Directory(codex.hooksDirectoryPath).create(recursive: true);
      scripts = SkillFolderCopyResult(
        copiedFiles: 0,
        copiedDirs: 0,
        sourcePath: cursor.hooksDirectoryPath,
        targetPath: codex.hooksDirectoryPath,
      );
    }

    final cursorJsonFile = File(cursor.hooksJsonPath);
    final skipped = <String>{};
    var converted = 0;
    final grouped = <String, List<Map<String, Object?>>>{};

    if (await cursorJsonFile.exists()) {
      final decoded = jsonDecode(await cursorJsonFile.readAsString());
      if (decoded is! Map) {
        throw const FormatException('hooks.json root must be an object');
      }
      final hooksNode = decoded['hooks'];
      if (hooksNode is Map) {
        // Legacy Cursor hooks.json format: { "hooks": { "event": [...] } }
        for (final entry in hooksNode.entries) {
          final cursorEvent = '${entry.key}';
          final codexEvent = _eventMap[cursorEvent];
          if (codexEvent == null) {
            skipped.add(cursorEvent);
            continue;
          }
          final items = entry.value;
          if (items is! List) continue;
          for (final item in items) {
            if (item is! Map) continue;
            final itemMap = Map<String, dynamic>.from(item);
            if (_isCursorOnlyGlobHook(
              cursorEvent,
              itemMap['matcher']?.toString(),
            )) {
              skipped.add('$cursorEvent(Glob)');
              continue;
            }
            if (HookTargetFilter.isAntigravityOnlyCommand(
              itemMap['command']?.toString(),
            )) {
              skipped.add('$cursorEvent(antigravity-only)');
              continue;
            }
            final group = _toCodexGroup(
              cursorEvent: cursorEvent,
              item: itemMap,
            );
            grouped.putIfAbsent(codexEvent, () => []).add(group);
            converted += 1;
          }
        }
      } else {
        // Antigravity hooks.json format: { "<hookName>": { "enabled": true, "PreToolUse": [ { "matcher": "...", "hooks": [...] } ] } }
        for (final namedEntry in decoded.entries) {
          final hookName = '${namedEntry.key}';
          final hookCfg = namedEntry.value;
          if (hookCfg is! Map) continue;
          if (hookCfg['enabled'] == false) continue;
          final skipReason = HookTargetFilter.skipReasonForNamedHook(
            hookName: hookName,
            hookConfig: hookCfg,
            target: 'codex',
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
            final codexEvent = _antigravityEventMap[evName];
            if (codexEvent == null) {
              skipped.add(evName);
              continue;
            }
            final items = evEntry.value;
            if (items is! List) continue;
            for (final item in items) {
              if (item is! Map) continue;
              final itemMap = Map<String, dynamic>.from(item);
              final normEv = evName == 'PreToolUse'
                  ? 'preToolUse'
                  : (evName == 'PostToolUse' ? 'postToolUse' : evName);
              if (_isCursorOnlyGlobHook(
                normEv,
                itemMap['matcher']?.toString(),
              )) {
                skipped.add('$evName(Glob)');
                continue;
              }
              if (itemMap['hooks'] is List) {
                final mapped = _toCodexGroupFromAntigravityGroup(
                  hookName: hookName,
                  groupMap: itemMap,
                  skipped: skipped,
                );
                if (mapped != null) {
                  grouped.putIfAbsent(codexEvent, () => []).add(mapped);
                  converted += 1;
                }
              } else {
                if (HookTargetFilter.isAntigravityOnlyCommand(
                  itemMap['command']?.toString(),
                )) {
                  skipped.add('$hookName(antigravity-only)');
                  continue;
                }
                final group = _toCodexGroup(
                  cursorEvent: evName,
                  item: itemMap,
                );
                grouped.putIfAbsent(codexEvent, () => []).add(group);
                converted += 1;
              }
            }
          }
        }
      }
    }

    final payload = <String, Object?>{
      'description':
          'Generated from Antigravity ~/.gemini/config/hooks.json by one-click conversion',
      'hooks': grouped,
    };
    final destJson = File(codex.hooksJsonPath);
    await ResilientFileOps.writeStringIfChanged(
      destJson,
      '${const JsonEncoder.withIndent('  ').convert(payload)}\n',
    );

    var enabledFlag = false;
    if (codexConfigTomlPath != null) {
      enabledFlag = await _ensureCodexHooksFeature(codexConfigTomlPath);
    }

    return CodexHooksConvertResult(
      copiedFiles: scripts.copiedFiles + 1,
      convertedHooks: converted,
      skippedEvents: (skipped.toList()..sort()),
      deletedEntries: scripts.deletedEntries,
      enabledFeatureFlag: enabledFlag,
    );
  }

  Map<String, Object?>? _toCodexGroupFromAntigravityGroup({
    required String hookName,
    required Map<String, dynamic> groupMap,
    required Set<String> skipped,
  }) {
    final rawHandlers = groupMap['hooks'];
    if (rawHandlers is! List || rawHandlers.isEmpty) return null;
    final handlers = <Map<String, Object?>>[];
    for (final h in rawHandlers) {
      if (h is! Map) continue;
      final hm = Map<String, dynamic>.from(h);
      final type = (hm['type']?.toString() ?? 'command').trim();
      final command = hm['command']?.toString();
      if (HookTargetFilter.isAntigravityOnlyCommand(command)) {
        skipped.add('$hookName(antigravity-only)');
        continue;
      }
      final prompt = hm['prompt']?.toString();
      final timeout = hm['timeout'];
      final out = <String, Object?>{'type': type.isEmpty ? 'command' : type};
      if (command != null && command.trim().isNotEmpty) {
        final relocated = relocateHookCommand(command.trim());
        out['command'] = relocated.unix;
        out['commandWindows'] = relocated.windows;
        out['statusMessage'] = _statusMessageForCommand(relocated.unix);
      }
      if (prompt != null && prompt.trim().isNotEmpty) {
        out['prompt'] = prompt.trim();
      }
      if (timeout is num) {
        out['timeout'] = timeout.toInt();
      }
      handlers.add(out);
    }
    if (handlers.isEmpty) return null;
    final outGroup = <String, Object?>{'hooks': handlers};
    final rawMatcher = groupMap['matcher']?.toString().trim() ?? '';
    if (rawMatcher.isNotEmpty) {
      outGroup['matcher'] = _mapAntigravityMatcher(rawMatcher);
    }
    return outGroup;
  }

  static String _mapAntigravityMatcher(String raw) {
    if (raw == '*' || raw.isEmpty) return raw;
    return raw
        .split('|')
        .map((tok) {
          final t = tok.trim();
          if (t == 'run_command') return 'Bash';
          if (t == 'read_file' || t == 'view_file') return 'Read';
          if (t == 'write_file' || t == 'edit_file') return 'Write';
          return t;
        })
        .where((t) => t.isNotEmpty)
        .toSet()
        .join('|');
  }

  Map<String, Object?> _toCodexGroup({
    required String cursorEvent,
    required Map<String, dynamic> item,
  }) {
    final matcher = _mapMatcher(cursorEvent, item['matcher']?.toString());
    final type = (item['type']?.toString() ?? 'command').trim();
    final command = item['command']?.toString();
    final prompt = item['prompt']?.toString();
    final timeout = item['timeout'];
    final handler = <String, Object?>{'type': type.isEmpty ? 'command' : type};
    if (command != null && command.trim().isNotEmpty) {
      final relocated = relocateHookCommand(command.trim());
      handler['command'] = relocated.unix;
      handler['commandWindows'] = relocated.windows;
      handler['statusMessage'] = _statusMessageForCommand(relocated.unix);
    }
    if (prompt != null && prompt.trim().isNotEmpty) {
      handler['prompt'] = prompt.trim();
    }
    if (timeout is num) {
      handler['timeout'] = timeout.toInt();
    }

    final group = <String, Object?>{
      'hooks': [handler],
    };
    if (matcher != null && matcher.isNotEmpty) {
      group['matcher'] = matcher;
    }
    return group;
  }

  String? _mapMatcher(String cursorEvent, String? matcher) {
    if (_shellEvents.contains(cursorEvent)) {
      return _defaultMatcher[cursorEvent];
    }
    final fallback = _defaultMatcher[cursorEvent];
    final raw = matcher?.trim() ?? '';
    if (raw.isEmpty) return fallback;
    if (raw == 'Shell') return 'Bash';
    return raw;
  }

  static bool _isCursorOnlyGlobHook(String cursorEvent, String? matcher) {
    if (cursorEvent != 'preToolUse' && cursorEvent != 'postToolUse') {
      return false;
    }
    var raw = (matcher ?? '').trim();
    if (raw.isEmpty) return false;
    raw = raw.replaceAll(RegExp(r'^\^|\$$'), '');
    if (raw.startsWith('(') && raw.endsWith(')')) {
      raw = raw.substring(1, raw.length - 1);
    }
    final tokens = raw
        .split('|')
        .map((t) => t.trim().toLowerCase())
        .where((t) => t.isNotEmpty)
        .toList();
    if (tokens.isEmpty) return false;
    return tokens.every((t) => t == 'glob' || t == 'glob_file_search');
  }

  /// 把指向 Cursor / Antigravity `hooks/` 的路径改写成 Codex 用户目录。
  static ({String unix, String windows}) relocateHookCommand(String command) {
    var unix = command.replaceAll(r'\', '/');
    for (final prefix in const [
      '%USERPROFILE%/.gemini/config/hooks/',
      '%USERPROFILE%/.cursor/hooks/',
      '%USERPROFILE%/.codex/hooks/',
      '~/.gemini/config/hooks/',
      '~/.cursor/hooks/',
      '~/.codex/hooks/',
      '.gemini/config/hooks/',
      '.cursor/hooks/',
      './hooks/',
    ]) {
      unix = unix.replaceAll(prefix, '~/.codex/hooks/');
    }
    unix = unix.replaceAllMapped(
      RegExp(r'''(^|[\s"'])hooks/'''),
      (m) => '${m[1]}~/.codex/hooks/',
    );
    final windows = unix.replaceAllMapped(
      RegExp(r'("?)~\/\.codex\/hooks\/([^\s"\x27]+)\1'),
      (m) => '"%USERPROFILE%\\.codex\\hooks\\${m[2]!.replaceAll('/', r'\')}"',
    );
    return (unix: unix, windows: windows);
  }

  Future<bool> _ensureCodexHooksFeature(String configTomlPath) async {
    final file = File(configTomlPath);
    var source = await file.exists() ? await file.readAsString() : '';
    final lines = source.split('\n');
    final featuresIndex = lines.indexWhere(
      (line) => line.trim() == '[features]',
    );
    var changed = false;

    if (featuresIndex == -1) {
      final trimmed = source.trimRight();
      const block = '[features]\nhooks = true\n';
      final next = trimmed.isEmpty ? block : '$trimmed\n\n$block';
      return ResilientFileOps.writeStringIfChanged(file, next);
    }

    var sectionEnd = lines.length;
    for (var index = featuresIndex + 1; index < lines.length; index += 1) {
      if (lines[index].trimLeft().startsWith('[')) {
        sectionEnd = index;
        break;
      }
    }

    final oldFlag = RegExp(r'^\s*codex_hooks\s*=\s*(true|false)\s*(?:#.*)?$');
    final hooksFlag = RegExp(r'^(\s*)hooks\s*=\s*(true|false)\s*(#.*)?$');
    var hasHooksFlag = false;
    for (var index = sectionEnd - 1; index > featuresIndex; index -= 1) {
      final line = lines[index];
      if (oldFlag.hasMatch(line)) {
        lines.removeAt(index);
        sectionEnd -= 1;
        changed = true;
        continue;
      }
      final match = hooksFlag.firstMatch(line);
      if (match != null) {
        lines[index] = '${match.group(1)}hooks = true${match.group(3) ?? ''}';
        hasHooksFlag = true;
        changed = changed || match.group(2) != 'true';
      }
    }
    if (!hasHooksFlag) {
      lines.insert(featuresIndex + 1, 'hooks = true');
      changed = true;
    }

    final next = lines.join('\n');
    if (!changed) return false;
    return ResilientFileOps.writeStringIfChanged(file, next);
  }

  /// 从命令行中提取脚本文件名作为 `statusMessage`，剥除首尾引号。
  static String _statusMessageForCommand(String command) {
    final trimmed = command.trim();
    final match = RegExp(
      r'''("([^"]+)"|'([^']+)'|(\S+))\s*$''',
    ).firstMatch(trimmed);
    final token = match?.group(2) ?? match?.group(3) ?? match?.group(4) ?? trimmed;
    final clean = token.replaceAll(r'\', '/');
    return p.posix.basename(clean);
  }
}

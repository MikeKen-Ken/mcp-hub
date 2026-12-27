import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:path/path.dart' as p;

import '../../common/sync_pack_filter.dart';
import '../../services/mcp_paths.dart';
import 'cursor_item_counts.dart';

/// Counts items in the authoritative Antigravity directories (not Hub cache).
///
/// Uses synchronous directory reads so counts match files that were just
/// written by Apply / Write to Clients.
class CursorItemCounter {
  const CursorItemCounter({
    this.mcpJsonPath,
    this.skillsDir,
    this.commandsDir,
    this.rulesDir,
    this.hooksJsonPath,
    this.hooksDir,
  });

  final String? mcpJsonPath;
  final String? skillsDir;
  final String? commandsDir;
  final String? rulesDir;
  final String? hooksJsonPath;
  final String? hooksDir;

  Future<CursorItemCounts> load() {
    final payload = (
      mcpJsonPath: mcpJsonPath ?? McpPaths.antigravityMcpConfigPath,
      skillsDir: skillsDir ?? McpPaths.antigravitySkillsPath,
      commandsDir: commandsDir,
      ruleTarget: rulesDir ?? McpPaths.antigravityGeminiMdPath,
      hooksJsonPath: hooksJsonPath ?? McpPaths.antigravityHooksJsonPath,
      hooksDir: hooksDir ?? McpPaths.antigravityHooksPath,
    );
    return Isolate.run(() => _loadCursorItemCountsIsolate(payload));
  }

  CursorItemCounts loadSync() {
    final ruleTarget = rulesDir ?? McpPaths.antigravityGeminiMdPath;
    return CursorItemCounts(
      mcp: countMcpServers(mcpJsonPath ?? McpPaths.antigravityMcpConfigPath),
      skills: countSkillPackages(skillsDir ?? McpPaths.antigravitySkillsPath),
      commands: commandsDir != null ? countNonDotFiles(commandsDir) : 0,
      rules: countRuleItems(ruleTarget),
      hooks: countHookFiles(
        jsonPath: hooksJsonPath ?? McpPaths.antigravityHooksJsonPath,
        scriptsDir: hooksDir ?? McpPaths.antigravityHooksPath,
      ),
    );
  }

  static int countRuleItems(String? path) {
    if (path == null || path.isEmpty) return 0;
    final type = FileSystemEntity.typeSync(path, followLinks: false);
    if (type == FileSystemEntityType.file) {
      try {
        return File(path).readAsStringSync().trim().isEmpty ? 0 : 1;
      } catch (_) {
        return 0;
      }
    }
    return countNonDotFiles(path);
  }

  static int countMcpServers(String? jsonPath) {
    if (jsonPath == null || jsonPath.isEmpty) return 0;
    try {
      final file = File(jsonPath);
      if (!file.existsSync()) return 0;
      final decoded = jsonDecode(file.readAsStringSync());
      if (decoded is! Map) return 0;
      final servers = decoded['mcpServers'];
      if (servers is! Map) return 0;
      var count = 0;
      for (final key in servers.keys) {
        if (key.toString().trim().isEmpty) continue;
        count += 1;
      }
      return count;
    } catch (_) {
      return 0;
    }
  }

  static int countSkillPackages(String? dirPath) {
    if (dirPath == null || dirPath.isEmpty) return 0;
    final dir = Directory(dirPath);
    if (!dir.existsSync()) return 0;
    var count = 0;
    for (final entity in dir.listSync(followLinks: false)) {
      if (entity is! Directory) continue;
      final name = p.basename(entity.path);
      if (name.startsWith('.')) continue;
      if (File(p.join(entity.path, 'SKILL.md')).existsSync()) count += 1;
    }
    return count;
  }

  static int countNonDotFiles(String? dirPath) {
    if (dirPath == null || dirPath.isEmpty) return 0;
    final root = Directory(dirPath);
    if (!root.existsSync()) return 0;
    var count = 0;
    final stack = <Directory>[root];
    while (stack.isNotEmpty) {
      final dir = stack.removeLast();
      final List<FileSystemEntity> children;
      try {
        children = dir.listSync(followLinks: false);
      } catch (_) {
        continue;
      }
      for (final entity in children) {
        if (entity is Link) continue;
        final name = p.basename(entity.path);
        if (name.startsWith('.')) continue;
        if (entity is Directory) {
          if (SyncPackFilter.shouldSkipSegment(name)) continue;
          stack.add(entity);
        } else if (entity is File) {
          count += 1;
        }
      }
    }
    return count;
  }

  static int countHookFiles({
    required String? jsonPath,
    required String? scriptsDir,
  }) {
    var count = 0;
    if (jsonPath != null && jsonPath.isNotEmpty) {
      final file = File(jsonPath);
      if (file.existsSync() && !p.basename(file.path).startsWith('.')) {
        count += 1;
      }
    }
    count += countNonDotFiles(scriptsDir);
    return count;
  }
}

CursorItemCounts _loadCursorItemCountsIsolate(
  ({
    String? mcpJsonPath,
    String? skillsDir,
    String? commandsDir,
    String? ruleTarget,
    String? hooksJsonPath,
    String? hooksDir,
  })
  payload,
) {
  return CursorItemCounts(
    mcp: CursorItemCounter.countMcpServers(payload.mcpJsonPath),
    skills: CursorItemCounter.countSkillPackages(payload.skillsDir),
    commands: payload.commandsDir != null
        ? CursorItemCounter.countNonDotFiles(payload.commandsDir)
        : 0,
    rules: CursorItemCounter.countRuleItems(payload.ruleTarget),
    hooks: CursorItemCounter.countHookFiles(
      jsonPath: payload.hooksJsonPath,
      scriptsDir: payload.hooksDir,
    ),
  );
}

import 'dart:io';

import '../../common/agent_platforms.dart';
import '../../common/app_locale.dart';
import '../../services/mcp_paths.dart';
import 'agent_resource_kind.dart';
import 'convert/antigravity_to_cursor_converter.dart';
import 'cursor_hooks_bundle.dart';
import 'skill_sync_result.dart';
import 'skill_target.dart';

/// 以本机 Antigravity 主源（`~/.gemini`）为源，向下转换到 Cursor。
class CursorConversion {
  const CursorConversion({
    this.converter = const AntigravityToCursorConverter(),
  });

  final AntigravityToCursorConverter converter;

  Future<SkillSyncResult> convert(AgentResourceKind resource) async {
    const target = SkillTarget.cursor;
    if (!resource.canConvertTo(target)) {
      return SkillSyncResult(
        ok: false,
        target: target,
        message: tr(
          '${resource.label} 暂无 Cursor 同步规则，未写入任何文件',
          '${resource.label} has no Cursor sync rule; no files were written',
        ),
      );
    }

    final configDir = McpPaths.cursorConfigDirectory;
    if (configDir == null) {
      throw StateError(
        tr('当前平台不支持 Cursor 同步', 'Cursor sync is not supported on this platform'),
      );
    }
    if (!await Directory(configDir).exists()) {
      return SkillSyncResult(
        ok: true,
        target: target,
        message: tr(
          'Cursor 未安装（未找到 $configDir），已跳过',
          'Cursor is not installed ($configDir not found), skipped',
        ),
      );
    }

    if (resource == AgentResourceKind.hook) {
      return _convertHooks();
    }

    final source = switch (resource) {
      AgentResourceKind.skill => McpPaths.antigravitySkillsPath,
      AgentResourceKind.rule => McpPaths.antigravityGeminiMdPath,
      _ => null,
    };
    final destination = AgentPlatforms.localResourcePath(resource, target);
    if (source == null || destination == null) {
      throw StateError(
        tr('当前平台不支持 Cursor 同步', 'Cursor sync is not supported on this platform'),
      );
    }
    final sourceExists = FileSystemEntity.typeSync(source) != FileSystemEntityType.notFound;
    if (!sourceExists) {
      return SkillSyncResult(
        ok: true,
        target: target,
        message: tr(
          'Antigravity ${resource.label} 主源不存在，跳过转换 → $source',
          'Antigravity ${resource.label} source not found, skipped → $source',
        ),
      );
    }

    return switch (resource) {
      AgentResourceKind.skill => _convertSkills(source, destination),
      _ => _convertRules(source, destination),
    };
  }

  Future<SkillSyncResult> _convertHooks() async {
    final source = CursorHooksLayout.antigravityUser();
    final target = CursorHooksLayout.cursorUser();
    if (source == null || target == null) {
      throw StateError(
        tr('当前平台不支持 Hook 转换', 'Hook conversion is not supported on this platform'),
      );
    }
    final hasJson = await File(source.hooksJsonPath).exists();
    final hooksDir = Directory(source.hooksDirectoryPath);
    final hasHooks = await hooksDir.exists() &&
        !await hooksDir.list(followLinks: false).isEmpty;
    if (!hasJson && !hasHooks) {
      return SkillSyncResult(
        ok: true,
        target: SkillTarget.cursor,
        message: tr(
          'Antigravity Hook 主源为空，已跳过（保留 Cursor 既有 hooks.json）',
          'Antigravity Hooks source is empty, skipped (kept existing Cursor hooks.json)',
        ),
      );
    }
    final result = await converter.convertHooks(source: source, target: target);
    final skipHint = result.skippedEvents.isEmpty
        ? ''
        : tr(
            '；已跳过无 Cursor 对应事件：${result.skippedEvents.join("、")}',
            '; skipped unsupported Cursor events: ${result.skippedEvents.join(", ")}',
          );
    return SkillSyncResult(
      ok: true,
      target: SkillTarget.cursor,
      deployedFiles: result.copiedFiles,
      packageCount: result.convertedHooks,
      message: tr(
        '已从 Antigravity 同步 ${result.convertedHooks} 条 Hook 到 Cursor'
            '（复制 ${result.copiedFiles} 个文件$skipHint）→ ${target.hooksJsonPath}',
        'Synced ${result.convertedHooks} Hooks from Antigravity to Cursor'
            ' (${result.copiedFiles} files$skipHint) → ${target.hooksJsonPath}',
      ),
    );
  }

  Future<SkillSyncResult> _convertSkills(
    String source,
    String destination,
  ) async {
    final result = await converter.convertSkills(
      sourceDir: source,
      targetDir: destination,
    );
    final removedHint = result.removedPackages == 0
        ? ''
        : tr(
            '；已清理 ${result.removedPackages} 个已移除的旧 Skill',
            '; removed ${result.removedPackages} stale managed Skills',
          );
    final errorHint = result.errors.isEmpty
        ? ''
        : tr(
            '；失败 ${result.errors.length} 个包（${result.errors.join('，')}）',
            '; failed ${result.errors.length} packages (${result.errors.join(', ')})',
          );
    return SkillSyncResult(
      ok: result.errors.isEmpty,
      target: SkillTarget.cursor,
      deployedFiles: result.copiedFiles,
      packageCount: result.packages,
      message: result.packages == 0 &&
              result.removedPackages == 0 &&
              result.errors.isEmpty
          ? tr(
              'Antigravity Skill 目录为空，未同步任何包 → $destination',
              'Antigravity Skill directory is empty, nothing synced → $destination',
            )
          : tr(
              '已从 Antigravity 同步 ${result.packages} 个 Skill 到 Cursor'
                  '（${result.copiedFiles} 个文件；保留目标端非托管 Skill$removedHint$errorHint）→ $destination',
              'Synced ${result.packages} Skills from Antigravity to Cursor '
                  '(${result.copiedFiles} files; unmanaged Cursor Skills are kept$removedHint$errorHint) → $destination',
            ),
    );
  }

  Future<SkillSyncResult> _convertRules(
    String source,
    String destination,
  ) async {
    final count = await converter.convertRules(
      sourcePath: source,
      cursorRulesDir: destination,
    );
    return SkillSyncResult(
      ok: true,
      target: SkillTarget.cursor,
      deployedFiles: count,
      packageCount: 0,
      message: count == 0
          ? tr(
              'Antigravity GEMINI.md 为空，已清理 Cursor 托管规则 → $destination',
              'Antigravity GEMINI.md is empty, cleared Cursor synced rule → $destination',
            )
          : tr(
              '已从 Antigravity GEMINI.md 同步 $count 份 Rule 到 Cursor (${AntigravityToCursorConverter.syncedRuleRelativePath}) → $destination',
              'Synced $count Rule(s) from Antigravity GEMINI.md to Cursor → $destination',
            ),
    );
  }
}

import '../common/agent_platforms.dart';
import '../common/app_locale.dart';
import '../features/antigravity_plugins/antigravity_plugins.dart';
import '../features/operation_logs/operation_logs.dart';
import '../features/skill_sync/orphan_skills_cleaner.dart';
import '../features/skill_sync/skill_sync_result.dart';

/// Logged maintenance and Antigravity sync actions orchestrated by HubController.
class HubMaintenanceActions {
  HubMaintenanceActions({
    required this.antigravityPlugins,
    required this.logRecorder,
    required this.setMessage,
    required this.notify,
    required this.refreshCounts,
    this.onAfterSync,
  });

  final AntigravityPluginSyncService antigravityPlugins;
  final OperationLogRecorder logRecorder;
  final void Function(String message) setMessage;
  final void Function() notify;
  final Future<void> Function() refreshCounts;
  final void Function()? onAfterSync;

  Future<SkillSyncResult> pullAntigravityPlugins() async {
    final result = await logRecorder.runSkillSyncLogged(
      category: OperationLogCategory.sync,
      action: tr(
        '下载 Antigravity 插件与配置',
        'Download Antigravity plugins & config',
      ),
      target: 'Antigravity',
      run: () => antigravityPlugins.pullFromWebDav(),
    );
    setMessage(result.message);
    notify();
    onAfterSync?.call();
    return result;
  }

  Future<SkillSyncResult> mergeAntigravityPlugins() async {
    final result = await logRecorder.runSkillSyncLogged(
      category: OperationLogCategory.sync,
      action: tr(
        '合并 Antigravity 插件与配置到缓存',
        'Merge Antigravity plugins & config into cache',
      ),
      target: 'Antigravity',
      run: () => antigravityPlugins.mergeFromWebDav(),
    );
    setMessage(result.message);
    notify();
    onAfterSync?.call();
    return result;
  }

  Future<SkillSyncResult> pushAntigravityPlugins() async {
    final result = await logRecorder.runSkillSyncLogged(
      category: OperationLogCategory.sync,
      action: tr(
        '上传 Antigravity 插件与配置',
        'Upload Antigravity plugins & config',
      ),
      target: 'Antigravity',
      run: () => antigravityPlugins.pushToWebDav(),
    );
    setMessage(result.message);
    notify();
    onAfterSync?.call();
    return result;
  }

  Future<SkillSyncResult> applyAntigravityPlugins({
    bool deferColdWhenRunning = false,
  }) async {
    final result = await logRecorder.runSkillSyncLogged(
      category: OperationLogCategory.apply,
      action: deferColdWhenRunning
          ? tr(
              '保守应用 Antigravity 插件与配置',
              'Apply Antigravity plugins & config (defer cold)',
            )
          : tr('应用 Antigravity 插件与配置', 'Apply Antigravity plugins & config'),
      target: 'Antigravity',
      run: () => antigravityPlugins.applyFromCache(
        deferColdWhenRunning: deferColdWhenRunning,
      ),
    );
    setMessage(result.message);
    await refreshCounts();
    return result;
  }

  Future<SkillSyncResult> restartAntigravityAndApplyPlugins() async {
    final result = await logRecorder.runSkillSyncLogged(
      category: OperationLogCategory.apply,
      action: tr(
        '平滑重启 Antigravity 并应用更新',
        'Restart Antigravity and apply updates',
      ),
      target: 'Antigravity',
      run: () => antigravityPlugins.restartAntigravityAndApply(),
    );
    setMessage(result.message);
    await refreshCounts();
    return result;
  }

  Future<OrphanSkillDeleteResult> cleanOrphanSkills({
    required List<OrphanSkillEntry> selectedEntries,
    String? deleteObsoleteCodexCachePath,
    OrphanSkillsCleaner cleaner = const OrphanSkillsCleaner(),
  }) async {
    final sw = Stopwatch()..start();
    final result = await cleaner.deleteSelected(
      selectedEntries: selectedEntries,
      deleteObsoleteCodexCachePath: deleteObsoleteCodexCachePath,
    );
    sw.stop();

    final message = formatOrphanCleanupMessage(result);
    final targets = <String>{
      for (final entry in selectedEntries)
        for (final loc in entry.locations) AgentPlatforms.labelOf(loc.target),
      if (deleteObsoleteCodexCachePath != null &&
          deleteObsoleteCodexCachePath.trim().isNotEmpty)
        tr('旧版 Codex 缓存', 'Obsolete Codex cache'),
    };
    final hasAnyDeletion =
        result.deletedDirectoryCount > 0 || result.deletedObsoleteCodexCache;

    await logRecorder.record(
      category: OperationLogCategory.apply,
      action: tr('清理多余 Skill', 'Clean extra Skills'),
      target: targets.isEmpty
          ? tr('目标端多余 Skill', 'Extra client Skills')
          : targets.join(' / '),
      ok: result.ok,
      partial: !result.ok && hasAnyDeletion,
      message: message,
      durationMs: sw.elapsedMilliseconds,
      deployedFiles: result.deletedDirectoryCount,
      packageCount: result.deletedSkillCount,
    );
    setMessage(message);
    await refreshCounts();
    return result;
  }

  static String formatOrphanCleanupMessage(OrphanSkillDeleteResult result) {
    if (!result.ok) {
      if (result.deletedSkillCount > 0 || result.deletedObsoleteCodexCache) {
        return tr(
          '部分清理失败（已清理 ${result.deletedSkillCount} 个 Skill）：${result.errors.join('；')}',
          'Partially failed (cleaned ${result.deletedSkillCount} Skills): ${result.errors.join('; ')}',
        );
      }
      return tr(
        '清理多余 Skill 失败：${result.errors.join('；')}',
        'Failed to clean extra Skills: ${result.errors.join('; ')}',
      );
    }

    final parts = <String>[];
    if (result.deletedSkillCount > 0) {
      parts.add(
        tr(
          '已清理 ${result.deletedSkillCount} 个多余 Skill（共 ${result.deletedDirectoryCount} 个目录）',
          'Cleaned ${result.deletedSkillCount} extra Skills (${result.deletedDirectoryCount} directories)',
        ),
      );
    }
    if (result.deletedObsoleteCodexCache) {
      parts.add(
        tr('已清理旧版废弃 Codex 缓存', 'Removed obsolete Codex cache directory'),
      );
    }
    if (parts.isEmpty) {
      return tr('未发现可清理的多余项', 'No extra items removed');
    }
    return parts.join(tr('；', '; '));
  }
}

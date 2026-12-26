/// Antigravity Hook 下发到 Cursor / Codex 时的过滤规则。
///
/// 统一跳过仅适用于 Antigravity 的 Hook（例如检测 `ask_question` /
/// `agy-choices` 的 `dangling-choice-guard`），同时支持在 `hooks.json`
/// 中通过 `antigravityOnly: true` 或 `targets: ["antigravity"]` 显式声明。
abstract final class HookTargetFilter {
  static const antigravityOnlyHookNames = <String>{
    'dangling-choice-guard',
  };

  static const _antigravityOnlyScriptNames = <String>{
    'dangling-choice-guard.mjs',
    'dangling-choice-guard.js',
  };

  /// 若具名 Hook 应在 [target] 平台跳过，返回记录在 `skippedEvents` 中的原因标签；
  /// 否则返回 `null`。
  static String? skipReasonForNamedHook({
    required String hookName,
    required Map<dynamic, dynamic> hookConfig,
    required String target,
  }) {
    if (hookConfig['antigravityOnly'] == true) {
      return '$hookName(antigravity-only)';
    }
    final targets = hookConfig['targets'];
    if (targets is List) {
      final allowed = targets
          .map((e) => e.toString().trim().toLowerCase())
          .where((e) => e.isNotEmpty)
          .toSet();
      if (!allowed.contains(target.toLowerCase())) {
        return '$hookName(target-filtered)';
      }
    }
    if (antigravityOnlyHookNames.contains(hookName.trim().toLowerCase())) {
      return '$hookName(antigravity-only)';
    }
    return null;
  }

  /// 判断单条 handler 的命令是否指向内置 Antigravity 专用脚本。
  static bool isAntigravityOnlyCommand(String? command) {
    if (command == null || command.trim().isEmpty) return false;
    final lower = command.replaceAll(r'\', '/').toLowerCase();
    for (final script in _antigravityOnlyScriptNames) {
      final pattern = RegExp(
        '(?:^|[\\s/"\'])${RegExp.escape(script)}(?:[\\s"\']|\$)',
      );
      if (pattern.hasMatch(lower)) {
        return true;
      }
    }
    return false;
  }
}

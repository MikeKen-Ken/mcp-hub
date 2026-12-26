import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart' show visibleForTesting;

import 'package:path/path.dart' as p;

/// Client config paths and Hub data directories.
abstract final class McpPaths {
  static final _profileKey = Object();

  /// Scope all conversion paths to one test, isolating from host env overrides.
  @visibleForTesting
  static T withProfile<T>(Directory home, T Function() run) =>
      runZoned(run, zoneValues: {_profileKey: home.absolute.path});

  static String get _userProfile {
    final fromEnv =
        Zone.current[_profileKey] as String? ??
        Platform.environment['USERPROFILE'] ??
        Platform.environment['HOME'];
    if (fromEnv != null && fromEnv.isNotEmpty) return fromEnv;
    return Directory.current.path;
  }

  static String? _envOverride(String name) {
    if (Zone.current[_profileKey] != null) return null;
    final value = Platform.environment[name]?.trim();
    if (value == null || value.isEmpty) return null;
    return value;
  }

  static String get cursorMcpJsonPath =>
      p.join(_userProfile, '.cursor', 'mcp.json');

  static String get cursorConfigDirectory => p.dirname(cursorMcpJsonPath);

  /// Codex 全局配置目录（未在测试隔离下时尊重 `$CODEX_HOME`，默认 `~/.codex`）。
  static String get codexConfigDirectory =>
      _envOverride('CODEX_HOME') ?? p.join(_userProfile, '.codex');

  static String get codexConfigTomlPath =>
      p.join(codexConfigDirectory, 'config.toml');

  /// Runtime checkouts live outside the packaged app install dir.
  static String get hubDataRoot => p.join(_userProfile, '.mcp-hub');

  static String get serversRoot => p.join(hubDataRoot, 'servers');

  static String get catalogPath => p.join(hubDataRoot, 'catalog.json');

  static String get syncBasePath => p.join(hubDataRoot, 'sync_base.json');

  static String get operationLogsPath =>
      p.join(hubDataRoot, 'operation_logs.json');

  /// 平台配置格式与转换能力契约（只读导出，供外部雷达/诊断工具读取，不含密钥）。
  static String get platformFormatsPath =>
      p.join(hubDataRoot, 'platform-formats.json');

  static String get snapshotsRoot => p.join(hubDataRoot, 'snapshots');

  static String get lastSyncBaselineZipPath =>
      p.join(snapshotsRoot, 'last_sync_baseline.zip');

  /// WebDAV 拉取后的 Skill 本地缓存根目录。
  static String get skillsCacheRoot => p.join(hubDataRoot, 'skills');

  static String get cursorSkillsCachePath => p.join(skillsCacheRoot, 'cursor');

  static String get antigravitySkillsCachePath =>
      p.join(skillsCacheRoot, 'antigravity');

  static String get codexSkillsCachePath => p.join(skillsCacheRoot, 'codex');

  static String get agentResourcesCacheRoot =>
      p.join(hubDataRoot, 'agent-resources');

  static String resourceCachePath(String resource, String target) =>
      resource == 'skills'
      ? p.join(skillsCacheRoot, target)
      : p.join(agentResourcesCacheRoot, resource, target);

  /// Cursor 个人 Skill 目录（勿写入 skills-cursor，那是内置目录）。
  static String get cursorSkillsPath =>
      p.join(_userProfile, '.cursor', 'skills');

  /// Codex Skill 目录。
  static String get codexSkillsPath => p.join(codexConfigDirectory, 'skills');

  static String get cursorCommandsPath =>
      p.join(_userProfile, '.cursor', 'commands');

  static String? get codexCommandsPath => null;

  static String get cursorHooksJsonPath =>
      p.join(_userProfile, '.cursor', 'hooks.json');

  static String get cursorHooksPath => p.join(_userProfile, '.cursor', 'hooks');

  static String get cursorRulesPath => p.join(_userProfile, '.cursor', 'rules');

  static String get codexRulesPath => p.join(codexConfigDirectory, 'rules');

  /// Codex global agent instructions (written by Antigravity `GEMINI.md` conversion).
  static String get codexAgentsMdPath =>
      p.join(codexConfigDirectory, 'AGENTS.md');

  static String get codexHooksJsonPath =>
      p.join(codexConfigDirectory, 'hooks.json');

  static String get codexHooksPath => p.join(codexConfigDirectory, 'hooks');

  /// OpenCode 全局配置目录（尊重 `$XDG_CONFIG_HOME`，默认 `~/.config/opencode`）。
  static String get openCodeConfigDirectory {
    final xdg = _envOverride('XDG_CONFIG_HOME');
    if (xdg != null) return p.join(xdg, 'opencode');
    return p.join(_userProfile, '.config', 'opencode');
  }

  static String? _cachedOpenCodeDir;
  static String? _cachedOpenCodeConfigPath;
  static int _cachedOpenCodeAtMs = 0;
  static const int _openCodeCacheTtlMs = 2000;

  @visibleForTesting
  static void resetOpenCodePathCache() {
    _cachedOpenCodeDir = null;
    _cachedOpenCodeConfigPath = null;
    _cachedOpenCodeAtMs = 0;
  }

  /// OpenCode MCP 配置（优先 `opencode.json`，若不存在而 `opencode.jsonc` 存在则选后者）。
  /// 结果按配置目录缓存 2s，避免 UI `build()` 重复执行同步 `existsSync()`。
  static String get openCodeMcpConfigPath {
    final dir = openCodeConfigDirectory;
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final elapsed = nowMs - _cachedOpenCodeAtMs;
    if (_cachedOpenCodeDir == dir &&
        _cachedOpenCodeConfigPath != null &&
        elapsed >= 0 &&
        elapsed < _openCodeCacheTtlMs) {
      return _cachedOpenCodeConfigPath!;
    }
    final jsonPath = p.join(dir, 'opencode.json');
    final jsoncPath = p.join(dir, 'opencode.jsonc');
    final resolved =
        (!File(jsonPath).existsSync() && File(jsoncPath).existsSync())
            ? jsoncPath
            : jsonPath;
    _cachedOpenCodeDir = dir;
    _cachedOpenCodeConfigPath = resolved;
    _cachedOpenCodeAtMs = nowMs;
    return resolved;
  }

  static String get openCodeSkillsPath =>
      p.join(openCodeConfigDirectory, 'skills');

  static String get openCodeRulesPath =>
      p.join(openCodeConfigDirectory, 'AGENTS.md');

  static String get openCodeCommandsPath =>
      p.join(openCodeConfigDirectory, 'commands');

  /// Google Antigravity 用户目录（`~/.gemini`，IDE / CLI 共用）。
  static String get antigravityHomeDirectory => p.join(_userProfile, '.gemini');

  /// Google Antigravity 全局配置目录（`~/.gemini/config`）。
  static String get antigravityConfigDirectory =>
      p.join(antigravityHomeDirectory, 'config');

  /// Antigravity MCP 配置（`~/.gemini/config/mcp_config.json`）。
  static String get antigravityMcpConfigPath =>
      p.join(antigravityConfigDirectory, 'mcp_config.json');

  /// Antigravity 全局 Skill 目录（`~/.gemini/config/skills`，IDE / CLI / App 共用）。
  static String get antigravitySkillsPath =>
      p.join(antigravityConfigDirectory, 'skills');

  /// Antigravity 全局 Rule 文件（`~/.gemini/GEMINI.md`，单个文件）。
  static String get antigravityGeminiMdPath =>
      p.join(_userProfile, '.gemini', 'GEMINI.md');

  /// Antigravity 全局 Hooks 配置（`~/.gemini/config/hooks.json`）与脚本目录。
  static String get antigravityHooksJsonPath =>
      p.join(antigravityConfigDirectory, 'hooks.json');

  static String get antigravityHooksPath =>
      p.join(antigravityConfigDirectory, 'hooks');

  /// Antigravity 全局插件目录（`~/.gemini/config/plugins`）。
  static String get antigravityPluginsPath =>
      p.join(antigravityConfigDirectory, 'plugins');

  /// Antigravity 主配置（`~/.gemini/config/config.json`，含插件清单与全局设置）。
  static String get antigravityConfigJsonPath =>
      p.join(antigravityConfigDirectory, 'config.json');

  /// Antigravity Sidecar 配置目录（`~/.gemini/config/sidecars`）。
  static String get antigravitySidecarsPath =>
      p.join(antigravityConfigDirectory, 'sidecars');

  /// Antigravity 插件持久化数据目录（`~/.gemini/antigravity/plugin_data`）。
  static String get antigravityPluginDataPath =>
      p.join(antigravityHomeDirectory, 'antigravity', 'plugin_data');

  /// Antigravity 插件 WebDAV 本地缓存目录。
  static String get antigravityPluginsCachePath =>
      p.join(agentResourcesCacheRoot, 'antigravity-plugins');

  static bool get isDesktopSupported =>
      Platform.isWindows || Platform.isLinux || Platform.isMacOS;
}

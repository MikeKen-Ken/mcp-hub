import 'skill_target.dart';

/// Folder resources that WebDAV can move between machines.
///
/// Remote source of truth is Antigravity (`~/.gemini`), as `{skills|rules|hooks}` packs.
/// Other clients are produced locally from Antigravity.
enum AgentResourceKind {
  skill,
  command,
  rule,
  hook;

  String get wireName => switch (this) {
    AgentResourceKind.skill => 'skills',
    AgentResourceKind.command => 'commands',
    AgentResourceKind.rule => 'rules',
    AgentResourceKind.hook => 'hooks',
  };

  String get label => switch (this) {
    AgentResourceKind.skill => 'Skill',
    AgentResourceKind.command => 'Command',
    AgentResourceKind.rule => 'Rule',
    AgentResourceKind.hook => 'Hook',
  };

  /// WebDAV 是否下载/上传该客户端目录（仅 Antigravity；Command 暂不支持）。
  bool supportsWebDav(SkillTarget target) =>
      this != AgentResourceKind.command && target == SkillTarget.antigravity;

  /// 该资源在 WebDAV 上下载/上传的客户端列表（除 Command 外恒为 Antigravity）。
  Iterable<SkillTarget> get webDavTargets => this == AgentResourceKind.command
      ? const []
      : const [SkillTarget.antigravity];

  /// 兼容旧名：等同 [webDavTargets]。
  Iterable<SkillTarget> get supportedTargets => webDavTargets;

  /// 兼容旧名：等同 [supportsWebDav]。
  bool supports(SkillTarget target) => supportsWebDav(target);

  /// 本机是否展示该客户端路径（含主源 Antigravity 及各下游转换产物）。
  bool supportsLocalPath(SkillTarget target) => switch ((this, target)) {
    (_, SkillTarget.workBuddy || SkillTarget.workBuddyAi) =>
      canConvertToWorkBuddy,
    (_, SkillTarget.deepSeekHarness) => canConvertToDeepSeek,
    (_, SkillTarget.doubao) => canConvertToDoubao,
    (AgentResourceKind.command, SkillTarget.antigravity) => false,
    (_, SkillTarget.antigravity) => true,
    (_, SkillTarget.cursor) => canConvertToCursor,
    (_, SkillTarget.codex) => this != AgentResourceKind.command,
    (_, SkillTarget.openCode) =>
      this == AgentResourceKind.skill || this == AgentResourceKind.rule,
  };

  /// 是否支持以本机 Antigravity 为源一键转换到 Codex。
  bool get canConvertToCodex => switch (this) {
    AgentResourceKind.command => false,
    AgentResourceKind.skill ||
    AgentResourceKind.rule ||
    AgentResourceKind.hook => true,
  };

  /// 是否支持以本机 Antigravity 为源一键转换到 Cursor。
  bool get canConvertToCursor =>
      this == AgentResourceKind.skill ||
      this == AgentResourceKind.rule ||
      this == AgentResourceKind.hook;

  /// 是否有已确认格式的转换器（主源 Antigravity 不再自转）。
  bool canConvertTo(SkillTarget target) => switch (target) {
    SkillTarget.codex => canConvertToCodex,
    SkillTarget.openCode =>
      this == AgentResourceKind.skill || this == AgentResourceKind.rule,
    SkillTarget.workBuddy || SkillTarget.workBuddyAi => canConvertToWorkBuddy,
    SkillTarget.deepSeekHarness => canConvertToDeepSeek,
    SkillTarget.doubao => canConvertToDoubao,
    SkillTarget.cursor => canConvertToCursor,
    SkillTarget.antigravity => false,
  };

  /// WorkBuddy 仅确认了 Skill（`skills/`）与 Rule（`rules/`）目录。
  bool get canConvertToWorkBuddy =>
      this == AgentResourceKind.skill || this == AgentResourceKind.rule;

  /// DeepSeek Harness 仅确认了 Skill（`~/.dsh/skills`）与 Rule（`~/.dsh/AGENTS.md`）。
  bool get canConvertToDeepSeek =>
      this == AgentResourceKind.skill || this == AgentResourceKind.rule;

  /// 豆包只确认了 Skill（工作区 `.user_skills`）；连接器在客户端内配置，
  /// Rule / Command / Hook 都没有对等目录。
  bool get canConvertToDoubao => this == AgentResourceKind.skill;

  /// Antigravity 是权威主源（不再作为下游转换目标）。
  bool get canConvertToAntigravity => false;
}

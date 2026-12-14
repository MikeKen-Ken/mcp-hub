import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

/// 自动配置备份设置。
class AutoBackupSettings {
  const AutoBackupSettings({
    this.enabled = true,
    this.directory,
    this.intervalMinutes = defaultIntervalMinutes,
    this.retentionDays = defaultRetentionDays,
  });

  static const defaultIntervalMinutes = 10;
  static const minIntervalMinutes = 1;
  static const defaultRetentionDays = 14;
  static const minRetentionDays = 1;

  final bool enabled;
  final String? directory;
  final int intervalMinutes;
  final int retentionDays;

  AutoBackupSettings copyWith({
    bool? enabled,
    String? directory,
    bool clearDirectory = false,
    int? intervalMinutes,
    int? retentionDays,
  }) {
    return AutoBackupSettings(
      enabled: enabled ?? this.enabled,
      directory: clearDirectory ? null : (directory ?? this.directory),
      intervalMinutes: _normalizeInterval(
        intervalMinutes ?? this.intervalMinutes,
      ),
      retentionDays: _normalizeRetention(retentionDays ?? this.retentionDays),
    );
  }

  Map<String, dynamic> toJson() => {
    'enabled': enabled,
    if (directory != null) 'directory': directory,
    'intervalMinutes': intervalMinutes,
    'retentionDays': retentionDays,
  };

  factory AutoBackupSettings.fromJson(Map<String, dynamic> json) {
    final rawDirectory = json['directory'] as String?;
    return AutoBackupSettings(
      enabled: json['enabled'] as bool? ?? true,
      directory: rawDirectory?.trim().isEmpty == true
          ? null
          : rawDirectory?.trim(),
      intervalMinutes: _normalizeInterval(
        json['intervalMinutes'] as int? ?? defaultIntervalMinutes,
      ),
      retentionDays: _normalizeRetention(
        json['retentionDays'] as int? ?? defaultRetentionDays,
      ),
    );
  }

  static int _normalizeInterval(int minutes) =>
      minutes < minIntervalMinutes ? minIntervalMinutes : minutes;

  static int _normalizeRetention(int days) =>
      days < minRetentionDays ? minRetentionDays : days;
}

/// 自动配置备份的持久化运行状态（避免重启后丢失上次备份指纹）。
class AutoBackupState {
  const AutoBackupState({
    this.lastFingerprint,
    this.lastBackupDirectory,
    this.lastBackupAt,
    this.lastBackupPath,
    this.lastCheckAt,
    this.lastCheckSkipped = false,
  });

  final String? lastFingerprint;
  final String? lastBackupDirectory;
  final DateTime? lastBackupAt;
  final String? lastBackupPath;
  final DateTime? lastCheckAt;
  final bool lastCheckSkipped;

  AutoBackupState copyWith({
    String? lastFingerprint,
    bool clearLastFingerprint = false,
    String? lastBackupDirectory,
    bool clearLastBackupDirectory = false,
    DateTime? lastBackupAt,
    bool clearLastBackupAt = false,
    String? lastBackupPath,
    bool clearLastBackupPath = false,
    DateTime? lastCheckAt,
    bool clearLastCheckAt = false,
    bool? lastCheckSkipped,
  }) {
    return AutoBackupState(
      lastFingerprint: clearLastFingerprint
          ? null
          : (lastFingerprint ?? this.lastFingerprint),
      lastBackupDirectory: clearLastBackupDirectory
          ? null
          : (lastBackupDirectory ?? this.lastBackupDirectory),
      lastBackupAt: clearLastBackupAt
          ? null
          : (lastBackupAt ?? this.lastBackupAt),
      lastBackupPath: clearLastBackupPath
          ? null
          : (lastBackupPath ?? this.lastBackupPath),
      lastCheckAt: clearLastCheckAt ? null : (lastCheckAt ?? this.lastCheckAt),
      lastCheckSkipped: lastCheckSkipped ?? this.lastCheckSkipped,
    );
  }

  Map<String, dynamic> toJson() => {
    if (lastFingerprint != null) 'lastFingerprint': lastFingerprint,
    if (lastBackupDirectory != null)
      'lastBackupDirectory': lastBackupDirectory,
    if (lastBackupAt != null)
      'lastBackupAt': lastBackupAt!.toUtc().toIso8601String(),
    if (lastBackupPath != null) 'lastBackupPath': lastBackupPath,
    if (lastCheckAt != null)
      'lastCheckAt': lastCheckAt!.toUtc().toIso8601String(),
    'lastCheckSkipped': lastCheckSkipped,
  };

  factory AutoBackupState.fromJson(Map<String, dynamic> json) {
    DateTime? parseTime(String key) {
      final raw = json[key] as String?;
      if (raw == null || raw.isEmpty) return null;
      return DateTime.tryParse(raw);
    }

    String? cleanText(String key) {
      final raw = (json[key] as String?)?.trim();
      return raw == null || raw.isEmpty ? null : raw;
    }

    return AutoBackupState(
      lastFingerprint: cleanText('lastFingerprint'),
      lastBackupDirectory: cleanText('lastBackupDirectory'),
      lastBackupAt: parseTime('lastBackupAt'),
      lastBackupPath: cleanText('lastBackupPath'),
      lastCheckAt: parseTime('lastCheckAt'),
      lastCheckSkipped: json['lastCheckSkipped'] as bool? ?? false,
    );
  }
}

class AutoBackupSettingsStore {
  AutoBackupSettingsStore({Future<SharedPreferences> Function()? prefsLoader})
    : _prefsLoader = prefsLoader ?? SharedPreferences.getInstance;

  static const _key = 'mcp_hub_auto_backup_settings';
  static const _stateKey = 'mcp_hub_auto_backup_state';

  final Future<SharedPreferences> Function() _prefsLoader;

  Future<AutoBackupSettings> load() async {
    final prefs = await _prefsLoader();
    final raw = prefs.getString(_key);
    if (raw == null || raw.isEmpty) return const AutoBackupSettings();
    try {
      return AutoBackupSettings.fromJson(
        jsonDecode(raw) as Map<String, dynamic>,
      );
    } catch (_) {
      return const AutoBackupSettings();
    }
  }

  Future<void> save(AutoBackupSettings settings) async {
    final prefs = await _prefsLoader();
    await prefs.setString(_key, jsonEncode(settings.toJson()));
  }

  Future<AutoBackupState> loadState() async {
    final prefs = await _prefsLoader();
    final raw = prefs.getString(_stateKey);
    if (raw == null || raw.isEmpty) return const AutoBackupState();
    try {
      return AutoBackupState.fromJson(
        jsonDecode(raw) as Map<String, dynamic>,
      );
    } catch (_) {
      return const AutoBackupState();
    }
  }

  Future<void> saveState(AutoBackupState state) async {
    final prefs = await _prefsLoader();
    await prefs.setString(_stateKey, jsonEncode(state.toJson()));
  }
}

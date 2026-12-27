import 'dart:convert';
import 'dart:io';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import '../../common/app_locale.dart';
import '../../common/app_theme_mode.dart';
import '../../models/mcp_server_entry.dart';
import '../../services/hub_mcp_constants.dart';
import '../app_update/app_update_constants.dart';
import '../config_backup/auto_backup_settings.dart';

/// Only used by the user-confirmed Hub transfer. Automatic catalog polling never
/// changes these device options or starts services based on imported flags.
class PortableSettings {
  PortableSettings(this.home);
  final String home;
  static const selection = 'mcp_hub_ag_plugin_selection';
  static const skipped = AppUpdateConstants.prefsSkippedVersion;

  String? _encodePath(String? value) {
    if (value == null || value.isEmpty) return null;
    if (p.equals(home, value)) return '~';
    if (p.isWithin(home, value)) {
      return '~/${p.relative(value, from: home).replaceAll('\\', '/')}';
    }
    return value;
  }

  String? _directory(Object? raw, String? fallback) {
    if (raw is! String || raw.isEmpty) return fallback;
    final path = raw == '~'
        ? home
        : raw.startsWith('~/')
        ? p.normalize(p.join(home, raw.substring(2)))
        : raw;
    if (raw.startsWith('~/') && !p.isWithin(home, path)) return fallback;
    if (!p.isAbsolute(path) ||
        path.startsWith(r'\\') ||
        path.startsWith('//')) {
      return fallback;
    }
    return Directory(path).existsSync() ? path : fallback;
  }

  Map<String, dynamic> exportServers(List<McpServerEntry> servers) => {
    for (final s in servers)
      if (!s.builtIn && s.id != HubMcpConstants.serverKey)
        s.id: {
          'envNames': s.requiredEnvNames,
          'enabled': s.enabled,
          'autoStart': s.autoStart,
          if (s.cwd != null) 'cwd': _encodePath(s.cwd),
          if (s.localPath != null) 'localPath': _encodePath(s.localPath),
        },
  };

  List<McpServerEntry> restoreServers(
    List<McpServerEntry> current,
    Map options,
  ) {
    return current.map((s) {
      final v = options[s.id];
      if (s.builtIn || s.id == HubMcpConstants.serverKey || v is! Map) return s;
      final names = (v['envNames'] as List? ?? const [])
          .whereType<String>()
          .where((n) => RegExp(r'^[^=\x00-\x1f]{1,256}$').hasMatch(n));
      return s.copyWith(
        envNames: {...s.env.keys, ...names}.toList()..sort(),
        enabled: v['enabled'] as bool?,
        autoStart: v['autoStart'] as bool?,
        cwd: _directory(v['cwd'], s.cwd),
        localPath: _directory(v['localPath'], s.localPath),
      );
    }).toList();
  }

  static Map<String, bool> _choices(Object? value) => {
    if (value is Map)
      for (final e in value.entries)
        if (e.key is String && e.value is bool)
          e.key as String: e.value as bool,
  };
  static Map<String, dynamic> exportUi(
    SharedPreferences prefs,
    AutoBackupSettings backup,
  ) {
    final overrides = prefs.getString(selection);
    return {
      'language': AppLocale.current.wireName,
      'theme': AppThemeMode.current.wireName,
      'backup': backup.copyWith(clearDirectory: true).toJson(),
      'selection': _choices(overrides == null ? null : jsonDecode(overrides)),
      if (prefs.getString(skipped) != null)
        'skipVersion': prefs.getString(skipped),
    };
  }

  static Future<AutoBackupSettings> restoreUi(
    SharedPreferences prefs,
    Map data,
    AutoBackupSettings old,
  ) async {
    if (data['selection'] is Map) {
      final merged = {
        ..._choices(jsonDecode(prefs.getString(selection) ?? '{}')),
        ..._choices(data['selection']),
      };
      if (!await prefs.setString(selection, jsonEncode(merged))) {
        throw StateError('Selection write failed');
      }
    }
    final skipVersion = data['skipVersion'];
    if (skipVersion is String && !await prefs.setString(skipped, skipVersion)) {
      throw StateError('Preference write failed');
    }
    final language = data['language'];
    if (language is String) {
      await AppLocale.setLanguage(AppLanguage.fromWire(language));
    }
    final theme = data['theme'];
    if (theme is String) {
      await AppThemeMode.setPreference(
        AppThemePreference.fromWire(theme),
      );
    }
    final backup = data['backup'];
    if (backup is! Map) return old;
    final remote = AutoBackupSettings.fromJson(
      Map<String, dynamic>.from(backup),
    );
    return remote.copyWith(
      directory: old.directory,
      clearDirectory: old.directory == null,
    );
  }
}

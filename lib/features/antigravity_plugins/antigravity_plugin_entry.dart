import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

/// Metadata for a plugin directory under `~/.gemini/config/plugins/<dirName>`.
class AntigravityPluginInfo {
  const AntigravityPluginInfo({
    required this.dirName,
    required this.name,
    required this.displayName,
    required this.version,
    required this.description,
    required this.path,
    required this.hasPackageJson,
    required this.hasNodeModules,
    required this.isExternalOrMarketplace,
  });

  final String dirName;
  final String name;
  final String displayName;
  final String version;
  final String description;
  final String path;
  final bool hasPackageJson;
  final bool hasNodeModules;
  final bool isExternalOrMarketplace;

  String get title => displayName.isNotEmpty ? displayName : name;

  static const Set<String> knownMarketplaceDirNames = {
    'gdocs',
    'gdrive',
    'gmail',
    'gsheets',
    'gslides',
    'gcalendar',
    'chrome-devtools-plugin',
    'android-cli-plugin',
    'gemini-api',
    'looker',
    'science-overview',
    'genomics',
  };

  static final RegExp _numericCatalogIdPattern = RegExp(r'^-?\d+$');

  static bool detectExternalOrMarketplace({
    required String dirName,
    required bool hasInstallReceipt,
  }) {
    if (hasInstallReceipt) return true;
    if (_numericCatalogIdPattern.hasMatch(dirName)) return true;
    return knownMarketplaceDirNames.contains(dirName.toLowerCase());
  }

  static Future<List<AntigravityPluginInfo>> scanDirectory(
    String pluginsDir,
  ) async {
    final root = Directory(pluginsDir);
    if (!await root.exists()) return const [];

    final out = <AntigravityPluginInfo>[];
    await for (final entity in root.list(followLinks: false)) {
      if (entity is! Directory) continue;
      final dirName = p.basename(entity.path);
      if (dirName.startsWith('.')) continue;

      final manifestFile = File(p.join(entity.path, 'plugin.json'));
      if (!await manifestFile.exists()) continue;

      String name = dirName;
      String displayName = '';
      String version = '';
      String description = '';
      try {
        final raw = await manifestFile.readAsString();
        final decoded = jsonDecode(raw);
        if (decoded is Map) {
          final rawName = decoded['name']?.toString().trim() ?? '';
          if (rawName.isNotEmpty) name = rawName;
          displayName = decoded['displayName']?.toString().trim() ?? '';
          version = decoded['version']?.toString().trim() ?? '';
          description = decoded['description']?.toString().trim() ?? '';
        }
      } catch (_) {
        // Keep folder-derived fallback metadata if plugin.json uses JSONC comments.
      }

      final hasReceipt = await File(
        p.join(entity.path, '.agy-install.json'),
      ).exists();
      final hasPkg = await File(p.join(entity.path, 'package.json')).exists();
      final hasModules = await Directory(
        p.join(entity.path, 'node_modules'),
      ).exists();

      out.add(
        AntigravityPluginInfo(
          dirName: dirName,
          name: name,
          displayName: displayName,
          version: version,
          description: description,
          path: entity.path,
          hasPackageJson: hasPkg,
          hasNodeModules: hasModules,
          isExternalOrMarketplace: detectExternalOrMarketplace(
            dirName: dirName,
            hasInstallReceipt: hasReceipt,
          ),
        ),
      );
    }

    out.sort((a, b) {
      if (a.isExternalOrMarketplace != b.isExternalOrMarketplace) {
        return a.isExternalOrMarketplace ? 1 : -1;
      }
      return a.dirName.toLowerCase().compareTo(b.dirName.toLowerCase());
    });
    return out;
  }
}

/// Persists explicit user plugin sync selection overrides across restarts.
class AntigravityPluginSelectionStore {
  AntigravityPluginSelectionStore({
    Future<SharedPreferences> Function()? prefsLoader,
  }) : _prefsLoader = prefsLoader ?? SharedPreferences.getInstance;

  static const _prefsKey = 'mcp_hub_ag_plugin_selection';

  final Future<SharedPreferences> Function() _prefsLoader;
  final Map<String, bool> _overrides = {};

  Map<String, bool> snapshot() => Map.unmodifiable(_overrides);

  bool isSelected(AntigravityPluginInfo plugin) {
    final override = _overrides[plugin.dirName];
    if (override != null) return override;
    return true;
  }

  Future<void> load() async {
    _overrides.clear();
    try {
      final prefs = await _prefsLoader();
      final raw = prefs.getString(_prefsKey);
      if (raw == null || raw.isEmpty) return;
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return;
      for (final entry in decoded.entries) {
        if (entry.value is bool) {
          _overrides[entry.key.toString()] = entry.value as bool;
        }
      }
    } catch (_) {}
  }

  Future<void> setSelected(String dirName, bool selected) async {
    _overrides[dirName] = selected;
    try {
      final prefs = await _prefsLoader();
      await prefs.setString(_prefsKey, jsonEncode(_overrides));
    } catch (_) {}
  }

  Future<void> setAllSelected(Map<String, bool> entries) async {
    if (entries.isEmpty) return;
    _overrides.addAll(entries);
    try {
      final prefs = await _prefsLoader();
      await prefs.setString(_prefsKey, jsonEncode(_overrides));
    } catch (_) {}
  }
}

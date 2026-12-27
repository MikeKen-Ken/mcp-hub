import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'last_sync_attempt.dart';

/// Persists the last WebDAV attempt per package across app restarts.
class LastSyncAttemptStore extends ChangeNotifier {
  LastSyncAttemptStore({Future<SharedPreferences> Function()? prefsLoader})
    : _prefsLoader = prefsLoader ?? SharedPreferences.getInstance;

  static const _prefsKey = 'mcp_hub_last_sync_attempts';

  final Future<SharedPreferences> Function() _prefsLoader;
  final Map<String, LastSyncAttempt> _attempts = {};
  bool _disposed = false;

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }

  LastSyncAttempt? get(String key) => _attempts[key];

  Map<String, LastSyncAttempt> snapshot() => Map.unmodifiable(_attempts);

  LastSyncAttempt? latest() {
    LastSyncAttempt? best;
    for (final attempt in _attempts.values) {
      if (best == null || attempt.at.isAfter(best.at)) best = attempt;
    }
    return best;
  }

  Map<String, Object?> toStatusJson() {
    return {
      for (final key in LastSyncAttemptKeys.all) key: _attempts[key]?.toJson(),
    };
  }

  Future<void> load() async {
    final hadEntries = _attempts.isNotEmpty;
    _attempts.clear();
    try {
      final prefs = await _prefsLoader();
      final raw = prefs.getString(_prefsKey);
      if (raw == null || raw.isEmpty) {
        if (hadEntries) _notify();
        return;
      }
      final decoded = jsonDecode(raw);
      if (decoded is! Map) {
        if (hadEntries) _notify();
        return;
      }
      for (final entry in decoded.entries) {
        final attempt = LastSyncAttempt.fromJson(
          entry.key.toString(),
          entry.value,
        );
        if (attempt != null) _attempts[attempt.packageKey] = attempt;
      }
      if (hadEntries || _attempts.isNotEmpty) {
        _notify();
      }
    } catch (_) {}
  }

  Future<void> record(String key, {required bool ok, DateTime? at}) async {
    final attempt = LastSyncAttempt(
      packageKey: key,
      ok: ok,
      at: (at ?? DateTime.now()).toUtc(),
    );
    _attempts[key] = attempt;
    _notify();
    try {
      final prefs = await _prefsLoader();
      await prefs.setString(
        _prefsKey,
        jsonEncode({
          for (final e in _attempts.entries) e.key: e.value.toJson(),
        }),
      );
    } catch (_) {}
  }
}

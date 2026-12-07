import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'webdav_config.dart';
import 'webdav_zip_paths.dart';

/// 单个压缩包在当前 WebDAV 目标下的增量同步状态指纹。
class PackageSyncState {
  const PackageSyncState({
    this.configScope,
    this.lastUploadedHash,
    this.remoteFingerprint,
    this.localCacheHash,
    this.cacheMatchesRemote = false,
  });

  final String? configScope;
  final String? lastUploadedHash;
  final String? remoteFingerprint;
  final String? localCacheHash;

  /// 仅当本地缓存是最近一次远端包的纯镜像（非 merge 混入本地产物）时为 true。
  final bool cacheMatchesRemote;

  PackageSyncState copyWith({
    String? configScope,
    String? lastUploadedHash,
    String? remoteFingerprint,
    String? localCacheHash,
    bool? cacheMatchesRemote,
    bool clearRemoteFingerprint = false,
  }) {
    return PackageSyncState(
      configScope: configScope ?? this.configScope,
      lastUploadedHash: lastUploadedHash ?? this.lastUploadedHash,
      remoteFingerprint: clearRemoteFingerprint
          ? null
          : (remoteFingerprint ?? this.remoteFingerprint),
      localCacheHash: localCacheHash ?? this.localCacheHash,
      cacheMatchesRemote: cacheMatchesRemote ?? this.cacheMatchesRemote,
    );
  }

  Map<String, dynamic> toJson() => {
    if (configScope != null) 'configScope': configScope,
    if (lastUploadedHash != null) 'lastUploadedHash': lastUploadedHash,
    if (remoteFingerprint != null) 'remoteFingerprint': remoteFingerprint,
    if (localCacheHash != null) 'localCacheHash': localCacheHash,
    if (cacheMatchesRemote) 'cacheMatchesRemote': true,
  };

  factory PackageSyncState.fromJson(Map<String, dynamic> json) {
    return PackageSyncState(
      configScope: json['configScope'] as String?,
      lastUploadedHash: json['lastUploadedHash'] as String?,
      remoteFingerprint: json['remoteFingerprint'] as String?,
      localCacheHash: json['localCacheHash'] as String?,
      cacheMatchesRemote: json['cacheMatchesRemote'] as bool? ?? false,
    );
  }
}

/// 持久化记录各压缩包的本地内容哈希与远端 ETag/Stat 指纹，供无变动快速跳过使用。
class PackageSyncStateStore {
  PackageSyncStateStore({Future<SharedPreferences> Function()? prefsLoader})
    : _prefsLoader = prefsLoader ?? SharedPreferences.getInstance;

  static const _key = 'mcp_hub_package_sync_state_v1';

  final Future<SharedPreferences> Function() _prefsLoader;
  final Map<String, PackageSyncState> _states = {};
  Future<void> _writeChain = Future<void>.value();

  PackageSyncState? get(String key) => _states[key];

  Map<String, PackageSyncState> snapshot() => Map.unmodifiable(_states);

  static String scopeFor(WebDavConfig config) {
    final normalizedUrl = config.serverUrl.trim().replaceAll(RegExp(r'/+$'), '');
    final raw =
        '$normalizedUrl|${config.username.trim()}|${WebDavZipPaths.remoteRoot(config)}';
    return sha256.convert(utf8.encode(raw)).toString();
  }

  Future<void> load() async {
    _states.clear();
    try {
      final prefs = await _prefsLoader();
      final raw = prefs.getString(_key);
      if (raw == null || raw.isEmpty) return;
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return;
      for (final entry in decoded.entries) {
        final value = entry.value;
        if (value is Map<String, dynamic>) {
          _states[entry.key.toString()] = PackageSyncState.fromJson(value);
        } else if (value is Map) {
          _states[entry.key.toString()] = PackageSyncState.fromJson(
            value.map((k, v) => MapEntry(k.toString(), v)),
          );
        }
      }
    } catch (_) {}
  }

  Future<void> save(String key, PackageSyncState state) {
    _states[key] = state;
    return _enqueuePersist();
  }

  Future<void> clear(String key) {
    _states.remove(key);
    return _enqueuePersist();
  }

  Future<void> _enqueuePersist() {
    final payload = jsonEncode({
      for (final e in _states.entries) e.key: e.value.toJson(),
    });
    _writeChain = _writeChain.then((_) async {
      try {
        final prefs = await _prefsLoader();
        await prefs.setString(_key, payload);
      } catch (_) {}
    });
    return _writeChain;
  }
}

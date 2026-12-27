import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import 'webdav_credential_store.dart';

/// WebDAV connection (credentials stay on this machine only).
class WebDavConfig {
  static const minPollIntervalSeconds = 60;
  static const maxPollIntervalSeconds = 600;
  static const defaultPollIntervalSeconds = 300;
  static const minPushDebounceSeconds = 5;
  static const maxPushDebounceSeconds = 60;
  static const defaultPushDebounceSeconds = 15;
  static const defaultRemotePath = '/AgentHub';

  const WebDavConfig({
    required this.enabled,
    required this.serverUrl,
    required this.username,
    required this.password,
    required this.remotePath,
    required this.autoSync,
    required this.autoPull,
    required this.pollIntervalSeconds,
    required this.pushDebounceSeconds,
    this.allowInsecureHttp = false,
  });

  final bool enabled;
  final String serverUrl;
  final String username;
  final String password;
  final String remotePath;
  final bool autoSync;
  final bool autoPull;
  final int pollIntervalSeconds;
  final int pushDebounceSeconds;
  final bool allowInsecureHttp;

  static int clampPollIntervalSeconds(int seconds) => seconds.clamp(
        minPollIntervalSeconds,
        maxPollIntervalSeconds,
      );

  static int clampPushDebounceSeconds(int seconds) => seconds.clamp(
        minPushDebounceSeconds,
        maxPushDebounceSeconds,
      );

  /// Returns `true` when [url] uses `http://` targeting a non-loopback host.
  static bool isNonLoopbackHttpUrl(String url) {
    final trimmed = url.trim();
    if (trimmed.isEmpty) return false;
    final uri = Uri.tryParse(trimmed);
    if (uri == null || uri.scheme.toLowerCase() != 'http') return false;
    final host = uri.host.toLowerCase();
    return host != '127.0.0.1' &&
        host != 'localhost' &&
        host != '::1' &&
        host != '[::1]';
  }

  bool get isConfigured =>
      serverUrl.trim().isNotEmpty &&
      username.trim().isNotEmpty &&
      password.isNotEmpty;

  WebDavConfig copyWith({
    bool? enabled,
    String? serverUrl,
    String? username,
    String? password,
    String? remotePath,
    bool? autoSync,
    bool? autoPull,
    int? pollIntervalSeconds,
    int? pushDebounceSeconds,
    bool? allowInsecureHttp,
  }) {
    return WebDavConfig(
      enabled: enabled ?? this.enabled,
      serverUrl: serverUrl ?? this.serverUrl,
      username: username ?? this.username,
      password: password ?? this.password,
      remotePath: remotePath ?? this.remotePath,
      autoSync: autoSync ?? this.autoSync,
      autoPull: autoPull ?? this.autoPull,
      pollIntervalSeconds: clampPollIntervalSeconds(
        pollIntervalSeconds ?? this.pollIntervalSeconds,
      ),
      pushDebounceSeconds: clampPushDebounceSeconds(
        pushDebounceSeconds ?? this.pushDebounceSeconds,
      ),
      allowInsecureHttp: allowInsecureHttp ?? this.allowInsecureHttp,
    );
  }

  /// Non-secret configuration JSON; passwords are never serialized here.
  Map<String, dynamic> toJson() => {
        'enabled': enabled,
        'serverUrl': serverUrl,
        'username': username,
        'remotePath': remotePath,
        'autoSync': autoSync,
        'autoPull': autoPull,
        'pollIntervalSeconds': pollIntervalSeconds,
        'pushDebounceSeconds': pushDebounceSeconds,
        'allowInsecureHttp': allowInsecureHttp,
      };

  factory WebDavConfig.fromJson(Map<String, dynamic> json) {
    return WebDavConfig(
      enabled: json['enabled'] as bool? ?? false,
      serverUrl: json['serverUrl'] as String? ?? '',
      username: json['username'] as String? ?? '',
      password: json['password'] as String? ?? '',
      remotePath: json['remotePath'] as String? ?? defaultRemotePath,
      autoSync: json['autoSync'] as bool? ?? true,
      autoPull: json['autoPull'] as bool? ?? true,
      pollIntervalSeconds: clampPollIntervalSeconds(
        json['pollIntervalSeconds'] as int? ?? defaultPollIntervalSeconds,
      ),
      pushDebounceSeconds: clampPushDebounceSeconds(
        json['pushDebounceSeconds'] as int? ?? defaultPushDebounceSeconds,
      ),
      allowInsecureHttp: json['allowInsecureHttp'] as bool? ?? false,
    );
  }

  static const empty = WebDavConfig(
    enabled: false,
    serverUrl: '',
    username: '',
    password: '',
    remotePath: defaultRemotePath,
    autoSync: true,
    autoPull: true,
    pollIntervalSeconds: defaultPollIntervalSeconds,
    pushDebounceSeconds: defaultPushDebounceSeconds,
    allowInsecureHttp: false,
  );
}

class WebDavConfigStore {
  WebDavConfigStore({
    WebDavCredentialStore? credentialStore,
    this.accountKey = defaultAccountKey,
  }) : _credentialStore =
           credentialStore ?? WebDavCredentialStore.createDefault();

  static const _key = 'mcp_hub_webdav_config';
  static const defaultAccountKey = 'default';

  final WebDavCredentialStore _credentialStore;
  final String accountKey;

  Future<WebDavConfig> load() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_key);
    if (raw == null || raw.isEmpty) return WebDavConfig.empty;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) return WebDavConfig.empty;
      final base = WebDavConfig.fromJson(decoded);

      if (decoded.containsKey('password')) {
        final legacyPassword = decoded['password'];
        if (legacyPassword is String && legacyPassword.isNotEmpty) {
          await _credentialStore.writePassword(accountKey, legacyPassword);
          final cleaned = Map<String, dynamic>.from(decoded)..remove('password');
          await prefs.setString(_key, jsonEncode(cleaned));
          return base.copyWith(password: legacyPassword);
        }
        final cleaned = Map<String, dynamic>.from(decoded)..remove('password');
        await prefs.setString(_key, jsonEncode(cleaned));
      }

      final storedPassword = await _credentialStore.readPassword(accountKey);
      return base.copyWith(password: storedPassword ?? '');
    } catch (_) {
      return WebDavConfig.empty;
    }
  }

  Future<void> save(WebDavConfig config) async {
    if (config.password.isEmpty) {
      await _credentialStore.deletePassword(accountKey);
    } else {
      await _credentialStore.writePassword(accountKey, config.password);
    }
    final prefs = await SharedPreferences.getInstance();
    final payload = config.toJson()..remove('password');
    await prefs.setString(_key, jsonEncode(payload));
  }
}

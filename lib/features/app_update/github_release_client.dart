import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show visibleForTesting;

import '../../common/app_locale.dart';
import 'app_update_constants.dart';
import 'github_release_models.dart';
import 'release_notes_plain_text.dart';

/// HTTP GET 结果（供单测注入）。
class ReleaseHttpResult {
  const ReleaseHttpResult({
    required this.statusCode,
    required this.body,
    this.rateLimitRemaining,
  });

  final int statusCode;
  final String body;
  final String? rateLimitRemaining;
}

/// 从 GitHub 拉取已发布版本。
///
/// 顺序：Atom（无 REST 限额）→ jsDelivr 版本列表（绕过 API 限额）→ GitHub REST API。
class GithubReleaseClient {
  GithubReleaseClient({
    HttpClient? httpClient,
    this.owner = AppUpdateConstants.owner,
    this.repo = AppUpdateConstants.repo,
    Future<ReleaseHttpResult> Function(Uri uri)? httpGet,
  }) : _httpClient = httpClient ?? HttpClient(),
       _httpGetOverride = httpGet {
    _httpClient.userAgent = AppUpdateConstants.userAgent;
    _httpClient.connectionTimeout = const Duration(seconds: 15);
  }

  static const int maxRedirects = 5;

  final HttpClient _httpClient;
  final Future<ReleaseHttpResult> Function(Uri uri)? _httpGetOverride;
  final String owner;
  final String repo;

  Uri get _atomUri => Uri.https('github.com', '/$owner/$repo/releases.atom');

  Uri get _jsdelivrUri =>
      Uri.https('data.jsdelivr.com', '/v1/packages/gh/$owner/$repo');

  Uri get _apiUri => Uri.https(
    'api.github.com',
    '/repos/$owner/$repo/releases',
    {'per_page': '10'},
  );

  Future<List<GithubReleaseInfo>> fetchReleases() async {
    final errors = <String>[];

    try {
      return await _fetchViaAtom();
    } catch (e) {
      errors.add('Atom：$e');
    }

    try {
      return await _fetchViaJsdelivr();
    } catch (e) {
      errors.add('jsDelivr：$e');
    }

    try {
      return await _fetchViaApi();
    } catch (e) {
      errors.add('API：$e');
    }

    throw StateError(
      tr(
        '读取 Release 失败：${errors.join('；')}',
        'Failed to read Release: ${errors.join('; ')}',
      ),
    );
  }

  Future<List<GithubReleaseInfo>> _fetchViaAtom() async {
    final result = await _get(_atomUri);
    _ensureOk(result, label: 'Atom');
    final releases = parseReleasesAtom(result.body, owner: owner, repo: repo);
    if (releases.isEmpty) {
      throw StateError(
        tr('Atom 中没有可用 Release', 'Atom contains no available Release'),
      );
    }
    return releases;
  }

  Future<List<GithubReleaseInfo>> _fetchViaJsdelivr() async {
    final result = await _get(_jsdelivrUri);
    _ensureOk(result, label: 'jsDelivr');
    return parseJsdelivrGhPackage(result.body, owner: owner, repo: repo);
  }

  Future<List<GithubReleaseInfo>> _fetchViaApi() async {
    final result = await _get(_apiUri);
    if (result.statusCode < 200 || result.statusCode >= 300) {
      final hint = result.statusCode == 403 && result.rateLimitRemaining == '0'
          ? tr(
              '（GitHub API 未认证限额已用尽；请稍后重试，或检查网络能否访问 github.com / data.jsdelivr.com）',
              ' (GitHub API unauthenticated rate limit exceeded; retry later or verify access to github.com / data.jsdelivr.com)',
            )
          : '';
      throw StateError(
        tr(
          '读取 GitHub Release 失败（HTTP ${result.statusCode}）$hint',
          'Failed to read GitHub Release (HTTP ${result.statusCode})$hint',
        ),
      );
    }
    final decoded = jsonDecode(result.body);
    if (decoded is! List) {
      throw const FormatException('Invalid GitHub Release response format');
    }
    return decoded
        .whereType<Map<String, dynamic>>()
        .map(GithubReleaseInfo.fromJson)
        .where((r) => !r.draft && r.tagName.isNotEmpty)
        .toList();
  }

  Future<String> windowsChecksum(GithubReleaseAsset asset) async {
    final result = await _get(Uri.parse('${asset.browserDownloadUrl}.sha256'));
    _ensureOk(result, label: 'SHA-256');
    final parts = result.body.trim().split(RegExp(r'\s+'));
    if (parts.length != 2 ||
        parts.last != asset.name ||
        !RegExp(r'^[a-fA-F0-9]{64}$').hasMatch(parts.first)) {
      throw const FormatException('Invalid release checksum');
    }
    return parts.first.toLowerCase();
  }

  Future<String?> optionalChecksum(GithubReleaseAsset asset) async {
    final result = await _get(Uri.parse('${asset.browserDownloadUrl}.sha256'));
    if (result.statusCode == 404) return null;
    _ensureOk(result, label: 'SHA-256');
    final parts = result.body.trim().split(RegExp(r'\s+'));
    if (parts.length != 2 ||
        parts.last != asset.name ||
        !RegExp(r'^[a-fA-F0-9]{64}$').hasMatch(parts.first)) {
      throw const FormatException('Invalid release checksum');
    }
    return parts.first.toLowerCase();
  }

  /// 下载到 [destination]，[onProgress] 为 0.0–1.0（未知总长时可能为 null）。
  Future<void> downloadAsset(
    GithubReleaseAsset asset,
    File destination, {
    void Function(double? progress)? onProgress,
  }) async {
    final response = await _openWithHttpsRedirects(
      'GET',
      Uri.parse(asset.browserDownloadUrl),
      connectTimeout: const Duration(seconds: 30),
      responseTimeout: const Duration(minutes: 5),
    );
    if (response.statusCode < 200 || response.statusCode >= 300) {
      await response.drain<void>();
      throw StateError(
        tr(
          '下载失败（HTTP ${response.statusCode}）',
          'Download failed (HTTP ${response.statusCode})',
        ),
      );
    }
    final total = response.contentLength;
    var received = 0;
    final sink = destination.openWrite();
    try {
      await for (final chunk in response.timeout(const Duration(seconds: 60))) {
        sink.add(chunk);
        received += chunk.length;
        if (onProgress != null) {
          if (total > 0) {
            onProgress(received / total);
          } else {
            onProgress(null);
          }
        }
      }
      await sink.flush();
    } finally {
      await sink.close();
    }
  }

  /// 用约定文件名解析当前平台安装包（不经过 REST API）。
  Future<GithubReleaseAsset?> resolvePlatformAsset(
    GithubReleaseInfo release, {
    required bool android,
    required bool windows,
  }) async {
    final version = release.versionLabel;
    final tags = <String>[
      release.tagName,
      if (!release.tagName.startsWith('v')) 'v${release.tagName}',
    ];
    final candidates = <String>[];
    if (android) {
      candidates.addAll([
        'McpHub-$version-android-arm64v8.apk',
        'app-release.apk',
      ]);
    }
    if (windows) {
      candidates.add('McpHub-$version-windows-x86-64.zip');
    }

    for (final tag in tags) {
      for (final name in candidates) {
        final url =
            'https://github.com/$owner/$repo/releases/download/$tag/$name';
        final ok = await _headExists(Uri.parse(url));
        if (!ok) continue;
        return GithubReleaseAsset(
          name: name,
          browserDownloadUrl: url,
          size: 0,
          updatedAt: release.publishedAt,
        );
      }
    }

    // Atom/约定名都失败时，回退到 Release 已带的 assets（API 路径）
    return pickAssetForPlatform(
      release.assets,
      android: android,
      windows: windows,
    );
  }

  @visibleForTesting
  Future<bool> headExistsForTest(Uri uri) => _headExists(uri);

  Future<bool> _headExists(Uri uri) async {
    try {
      final response = await _openWithHttpsRedirects('HEAD', uri);
      await response.drain<void>();
      if (response.statusCode >= 200 && response.statusCode < 400) {
        return true;
      }
      if (response.statusCode == 404 || response.statusCode == 410) {
        return false;
      }
    } on StateError {
      rethrow;
    } catch (_) {
      // Fall through to Range GET when HEAD fails or is blocked.
    }
    try {
      final response = await _openWithHttpsRedirects(
        'GET',
        uri,
        rangeZero: true,
      );
      final ok = response.statusCode >= 200 && response.statusCode < 400;
      if (response.statusCode == 200 &&
          (response.contentLength < 0 || response.contentLength > 64 * 1024)) {
        // Server ignored Range header; detach and destroy socket instead of draining full body.
        try {
          final socket = await response.detachSocket();
          socket.destroy();
        } catch (_) {}
        return true;
      }
      await response.drain<void>();
      return ok;
    } on StateError {
      rethrow;
    } catch (_) {
      return false;
    }
  }

  static bool _isAllowedInitialUri(Uri uri) {
    if (uri.isScheme('https')) return true;
    if (uri.isScheme('http')) {
      final host = uri.host.toLowerCase();
      return host == '127.0.0.1' || host == 'localhost' || host == '::1';
    }
    return false;
  }

  Future<HttpClientResponse> _openWithHttpsRedirects(
    String method,
    Uri initialUri, {
    bool rangeZero = false,
    Duration connectTimeout = const Duration(seconds: 30),
    Duration responseTimeout = const Duration(seconds: 30),
  }) async {
    if (!_isAllowedInitialUri(initialUri)) {
      throw StateError(
        tr(
          '已拦截非 HTTPS 请求地址：$initialUri',
          'Blocked non-HTTPS request URL: $initialUri',
        ),
      );
    }
    var currentUri = initialUri;
    for (var redirectCount = 0; ; redirectCount++) {
      final request = await _httpClient
          .openUrl(method, currentUri)
          .timeout(connectTimeout);
      _applyHeaders(request, currentUri);
      if (rangeZero) {
        request.headers.set(HttpHeaders.rangeHeader, 'bytes=0-0');
      }
      request.followRedirects = false;
      final response = await request.close().timeout(responseTimeout);
      final status = response.statusCode;
      final isRedirect =
          status == 301 ||
          status == 302 ||
          status == 303 ||
          status == 307 ||
          status == 308;
      if (!isRedirect) {
        return response;
      }
      await response.drain<void>();
      final location = response.headers.value(HttpHeaders.locationHeader);
      if (location == null || location.trim().isEmpty) {
        throw StateError(
          tr(
            '重定向响应缺少 Location 头（HTTP $status）',
            'Redirect response missing Location header (HTTP $status)',
          ),
        );
      }
      final nextUri = currentUri.resolve(location.trim());
      if (!nextUri.isScheme('https')) {
        throw StateError(
          tr(
            '已拦截非 HTTPS 重定向目标：$nextUri',
            'Blocked non-HTTPS redirect target: $nextUri',
          ),
        );
      }
      if (redirectCount >= maxRedirects) {
        throw StateError(
          tr(
            '重定向次数过多（超过 $maxRedirects 次）',
            'Too many redirects (exceeded $maxRedirects)',
          ),
        );
      }
      currentUri = nextUri;
    }
  }

  Future<ReleaseHttpResult> _get(Uri uri) async {
    final override = _httpGetOverride;
    if (override != null) {
      return override(uri);
    }
    final response = await _openWithHttpsRedirects('GET', uri);
    final body = await response
        .transform(utf8.decoder)
        .join()
        .timeout(const Duration(seconds: 30));
    return ReleaseHttpResult(
      statusCode: response.statusCode,
      body: body,
      rateLimitRemaining: response.headers.value('x-ratelimit-remaining'),
    );
  }

  void _ensureOk(ReleaseHttpResult result, {required String label}) {
    if (result.statusCode < 200 || result.statusCode >= 300) {
      throw StateError('$label HTTP ${result.statusCode}');
    }
  }

  void _applyHeaders(HttpClientRequest request, Uri uri) {
    request.headers.set(
      HttpHeaders.userAgentHeader,
      AppUpdateConstants.userAgent,
    );
    final accept = switch (uri.host) {
      'api.github.com' => 'application/vnd.github+json',
      'data.jsdelivr.com' => 'application/json',
      _ when uri.path.endsWith('.atom') => 'application/atom+xml, */*',
      _ => '*/*',
    };
    request.headers.set(HttpHeaders.acceptHeader, accept);
  }

  void close() => _httpClient.close(force: true);
}

/// 解析 GitHub releases.atom（供单测）。
List<GithubReleaseInfo> parseReleasesAtom(
  String atom, {
  required String owner,
  required String repo,
}) {
  final results = <GithubReleaseInfo>[];
  final entryPattern = RegExp(r'<entry>([\s\S]*?)</entry>');
  for (final match in entryPattern.allMatches(atom)) {
    final block = match.group(1)!;
    final link =
        RegExp(
          r'rel="alternate"[^>]*href="([^"]+)"',
        ).firstMatch(block)?.group(1) ??
        RegExp(
          r'href="([^"]+/releases/tag/[^"]+)"',
        ).firstMatch(block)?.group(1);
    if (link == null) continue;
    final tagMatch = RegExp(r'/releases/tag/([^/"\s]+)').firstMatch(link);
    if (tagMatch == null) continue;
    final tagName = tagMatch.group(1)!;
    final title =
        RegExp(r'<title>([^<]*)</title>').firstMatch(block)?.group(1) ??
        tagName;
    final updated = RegExp(
      r'<updated>([^<]*)</updated>',
    ).firstMatch(block)?.group(1);
    final rawContent = RegExp(
      r'<content[^>]*>([\s\S]*?)</content>',
    ).firstMatch(block)?.group(1);
    // Atom 的 content 是 HTML（实体编码），解码后转为软件内可读纯文本
    final body = rawContent == null
        ? ''
        : releaseNotesToPlainText(_decodeBasicXml(rawContent));

    final versionLabel = tagName.startsWith('v') || tagName.startsWith('V')
        ? tagName.substring(1)
        : tagName;
    results.add(
      GithubReleaseInfo(
        tagName: tagName,
        name: _decodeBasicXml(title),
        body: body,
        htmlUrl: link,
        draft: false,
        prerelease: versionLabel.contains('-'),
        publishedAt: DateTime.tryParse(updated ?? ''),
        assets: const [],
      ),
    );
  }
  return results;
}

/// 解析 jsDelivr GitHub 包版本列表（无 GitHub REST 限额）。
List<GithubReleaseInfo> parseJsdelivrGhPackage(
  String jsonText, {
  required String owner,
  required String repo,
}) {
  final decoded = jsonDecode(jsonText);
  if (decoded is! Map<String, dynamic>) {
    throw const FormatException('Invalid jsDelivr response format');
  }
  final versions = decoded['versions'];
  if (versions is! List || versions.isEmpty) {
    throw StateError('jsDelivr contains no available versions');
  }

  final results = <GithubReleaseInfo>[];
  for (final item in versions) {
    if (item is! Map) continue;
    final version = '${item['version'] ?? ''}'.trim();
    if (version.isEmpty) continue;
    final tagName = version.startsWith('v') || version.startsWith('V')
        ? version
        : 'v$version';
    final prerelease = version.contains('-');
    results.add(
      GithubReleaseInfo(
        tagName: tagName,
        name: version,
        body: '',
        htmlUrl: 'https://github.com/$owner/$repo/releases/tag/$tagName',
        draft: false,
        prerelease: prerelease,
        publishedAt: null,
        assets: const [],
      ),
    );
  }
  if (results.isEmpty) {
    throw StateError(
      tr('jsDelivr 中没有可用版本', 'jsDelivr contains no available versions'),
    );
  }
  return results;
}

String _decodeBasicXml(String input) {
  return input
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>')
      .replaceAll('&quot;', '"')
      .replaceAll('&#39;', "'")
      .replaceAll('&amp;', '&');
}

/// 按平台挑选 Release 资源（API 返回的 assets 列表）。
GithubReleaseAsset? pickAssetForPlatform(
  List<GithubReleaseAsset> assets, {
  required bool android,
  required bool windows,
}) {
  final lower = assets.map((a) => (a, a.name.toLowerCase())).toList();
  if (android) {
    for (final (asset, name) in lower) {
      if (name.contains(AppUpdateConstants.androidAssetHint) &&
          name.endsWith('.apk')) {
        return asset;
      }
    }
    for (final (asset, name) in lower) {
      if (name.endsWith('.apk')) return asset;
    }
  }
  if (windows) {
    for (final (asset, name) in lower) {
      if (name.contains(AppUpdateConstants.windowsAssetHint) &&
          name.endsWith('.zip')) {
        return asset;
      }
    }
    for (final (asset, name) in lower) {
      if (name.endsWith('.zip')) return asset;
    }
  }
  return null;
}

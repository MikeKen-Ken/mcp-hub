import 'dart:async';
import 'dart:collection';
import 'dart:io' as io;

import 'package:flutter/foundation.dart';
import 'package:webdav_client/webdav_client.dart';

import '../common/app_locale.dart';
import '../common/writable_temp.dart';
import 'webdav_config.dart';
import 'webdav_zip_paths.dart';

/// 远端资源 ETag / If-None-Match 前置条件校验失败（HTTP 412）。
class WebDavPreconditionFailedException implements Exception {
  WebDavPreconditionFailedException(this.remotePath, [this.statusCode = 412]);

  final String remotePath;
  final int statusCode;

  @override
  String toString() =>
      'WebDavPreconditionFailedException($statusCode): $remotePath';
}

/// 远端 WebDAV 文件的元信息快照（供增量比对与缓存跳过使用）。
class RemoteFileStat {
  const RemoteFileStat({this.eTag, this.size, this.modifiedAt});

  final String? eTag;
  final int? size;
  final DateTime? modifiedAt;

  String? get fingerprint {
    final tag = eTag?.trim();
    if (tag != null && tag.isNotEmpty) {
      return size != null ? 'etag:$tag|size:$size' : 'etag:$tag';
    }
    if (modifiedAt != null) {
      return 'mtime:${modifiedAt!.toUtc().millisecondsSinceEpoch}|size:${size ?? -1}';
    }
    return null;
  }
}

class _ConcurrencyGate {
  _ConcurrencyGate(this.maxConcurrent) : assert(maxConcurrent > 0);

  final int maxConcurrent;
  int _active = 0;
  final Queue<Completer<void>> _waiters = Queue<Completer<void>>();

  Future<T> run<T>(Future<T> Function() action) async {
    if (_active >= maxConcurrent) {
      final waiter = Completer<void>();
      _waiters.add(waiter);
      await waiter.future;
    }
    _active += 1;
    try {
      return await action();
    } finally {
      _active -= 1;
      if (_waiters.isNotEmpty) {
        _waiters.removeFirst().complete();
      }
    }
  }
}

class _DirCacheEntry {
  _DirCacheEntry(this.entries, this.cachedAt);

  final Map<String, RemoteFileStat> entries;
  final DateTime cachedAt;
}

/// 把单个本地文件或内存字节流覆盖上传 / 下载到 WebDAV（用于固定名 zip）。
class WebDavZipTransfer {
  WebDavZipTransfer({
    int maxConcurrentTransfers = 3,
    this.dirCacheTtl = const Duration(seconds: 5),
  }) : _transferGate = _ConcurrencyGate(maxConcurrentTransfers);

  final _ConcurrencyGate _transferGate;
  final Duration dirCacheTtl;

  String? _cachedClientKey;
  Client? _cachedClient;

  final Map<String, _DirCacheEntry> _dirCache = {};
  final Map<String, Future<Map<String, RemoteFileStat>>> _pendingDirReads = {};
  final Set<String> _ensuredDirs = {};

  /// 弱 ETag（`W/"..."`）或空值不能用于强语义 `If-Match`。
  static bool isWeakETag(String? etag) {
    if (etag == null) return true;
    final trimmed = etag.trim();
    if (trimmed.isEmpty) return true;
    return trimmed.startsWith('W/') || trimmed.startsWith('w/');
  }

  Client? clientFor(WebDavConfig config) {
    if (!config.isConfigured) return null;
    if (WebDavConfig.isNonLoopbackHttpUrl(config.serverUrl) &&
        !config.allowInsecureHttp) {
      throw StateError(
        tr(
          '已拦截不安全的明文 HTTP WebDAV 地址：${config.serverUrl}。请改用 HTTPS，或在 WebDAV 设置中明确确认允许明文 HTTP。',
          'Blocked insecure plaintext HTTP WebDAV URL: ${config.serverUrl}. Use HTTPS or explicitly confirm allowing insecure HTTP in WebDAV settings.',
        ),
      );
    }
    var url = config.serverUrl.trim();
    if (!url.endsWith('/')) url = '$url/';
    final user = config.username.trim();
    final key = '$url|$user|${config.password}|${config.allowInsecureHttp}';
    final existing = _cachedClient;
    if (existing != null && _cachedClientKey == key) {
      return existing;
    }
    final client = newClient(
      url,
      user: user,
      password: config.password,
      debug: false,
    );
    client.setReceiveTimeout(120000);
    client.setSendTimeout(120000);
    _dirCache.clear();
    _pendingDirReads.clear();
    _ensuredDirs.clear();
    _cachedClientKey = key;
    _cachedClient = client;
    return client;
  }

  Future<void> ensureParentDir(
    Client client,
    String path, {
    bool force = false,
  }) async {
    final idx = path.lastIndexOf('/');
    if (idx <= 0) return;
    final dir = path.substring(0, idx);
    if (dir.isEmpty || dir == '/') return;
    final cacheKey = '${identityHashCode(client)}|$dir';
    if (!force && _ensuredDirs.contains(cacheKey)) {
      return;
    }
    try {
      await client.mkdirAll(dir);
      _ensuredDirs.add(cacheKey);
    } catch (error) {
      final msg = error.toString().toLowerCase();
      if (msg.contains('405') ||
          msg.contains('409') ||
          msg.contains('exist')) {
        _ensuredDirs.add(cacheKey);
      }
    }
  }

  Future<void> uploadBytes({
    required Client client,
    required Uint8List bytes,
    required String remotePath,
  }) {
    return _transferGate.run(() async {
      final parentKey = _parentCacheKey(client, remotePath);
      final usedCachedDir = parentKey != null && _ensuredDirs.contains(parentKey);
      await ensureParentDir(client, remotePath);
      try {
        await client.write(remotePath, bytes);
      } catch (error) {
        if (usedCachedDir && _looksLikeMissingParentDir(error)) {
          await ensureParentDir(client, remotePath, force: true);
          await client.write(remotePath, bytes);
        } else {
          rethrow;
        }
      }
      invalidateDirCacheForPath(client, remotePath);
    });
  }

  /// 带 `If-Match` / `If-None-Match: *` 条件头的原子上传。
  ///
  /// - 仅在 [ifNoneMatch] 为 true 或 [expectedETag] 为非空强 ETag 时发送条件头；
  /// - 弱 ETag（`W/"..."`）或缺失 ETag 时自动省略 `If-Match` 并回退至 [uploadBytes]；
  /// - 遇到不提供 `client.c` 的测试 mock `Client` 时优雅回退至 [uploadBytes]；
  /// - 远端返回 HTTP 412 时抛出 [WebDavPreconditionFailedException]。
  Future<void> uploadBytesConditional({
    required Client client,
    required Uint8List bytes,
    required String remotePath,
    String? expectedETag,
    bool ifNoneMatch = false,
  }) async {
    final normalizedETag = expectedETag?.trim();
    final useIfMatch =
        !ifNoneMatch &&
        normalizedETag != null &&
        normalizedETag.isNotEmpty &&
        !isWeakETag(normalizedETag);
    if (!ifNoneMatch && !useIfMatch) {
      return uploadBytes(
        client: client,
        bytes: bytes,
        remotePath: remotePath,
      );
    }

    final dio = _tryExtractWdDio(client);
    if (dio == null) {
      return uploadBytes(
        client: client,
        bytes: bytes,
        remotePath: remotePath,
      );
    }

    return _transferGate.run(() async {
      final parentKey = _parentCacheKey(client, remotePath);
      final usedCachedDir =
          parentKey != null && _ensuredDirs.contains(parentKey);
      await ensureParentDir(client, remotePath);

      Future<dynamic> sendPut() async {
        try {
          if (client.auth.type == AuthType.NoAuth) {
            await dio.wdOptions(client, '/');
          }
        } on NoSuchMethodError {
          // Mock client without auth field.
        } catch (_) {
          // Fall through; PUT request below still negotiates auth if needed.
        }
        return dio.req<dynamic>(
          client,
          'PUT',
          remotePath,
          data: Stream.fromIterable([bytes]),
          optionsHandler: (options) {
            options.headers ??= <String, dynamic>{};
            options.headers!['content-length'] = bytes.length;
            if (ifNoneMatch) {
              options.headers!['if-none-match'] = '*';
            } else if (useIfMatch) {
              options.headers!['if-match'] = normalizedETag;
            }
          },
        );
      }

      dynamic resp;
      try {
        resp = await sendPut();
      } on NoSuchMethodError {
        // Handle partial mock clients that expose `c` but omit `c.req`.
        await ensureParentDir(client, remotePath);
        await client.write(remotePath, bytes);
        invalidateDirCacheForPath(client, remotePath);
        return;
      }

      var status = resp.statusCode as int?;
      if (usedCachedDir && (status == 404 || status == 409)) {
        await ensureParentDir(client, remotePath, force: true);
        resp = await sendPut();
        status = resp.statusCode as int?;
      }

      if (status == 412) {
        invalidateDirCacheForPath(client, remotePath);
        throw WebDavPreconditionFailedException(remotePath, status ?? 412);
      }
      if (status == 200 || status == 201 || status == 204) {
        invalidateDirCacheForPath(client, remotePath);
        return;
      }
      final reason = resp.statusMessage?.toString();
      throw io.HttpException(
        'WebDAV conditional PUT failed (HTTP ${status ?? 'unknown'}'
        '${reason == null || reason.isEmpty ? '' : ' $reason'}): $remotePath',
      );
    });
  }

  static WdDio? _tryExtractWdDio(Client client) {
    try {
      final dynamic raw = client.c;
      return raw is WdDio ? raw : null;
    } on NoSuchMethodError {
      return null;
    }
  }

  Future<void> uploadFile({
    required Client client,
    required String localPath,
    required String remotePath,
  }) {
    return _transferGate.run(() async {
      final parentKey = _parentCacheKey(client, remotePath);
      final usedCachedDir = parentKey != null && _ensuredDirs.contains(parentKey);
      await ensureParentDir(client, remotePath);
      try {
        await client.writeFromFile(localPath, remotePath);
      } catch (error) {
        if (usedCachedDir && _looksLikeMissingParentDir(error)) {
          await ensureParentDir(client, remotePath, force: true);
          await client.writeFromFile(localPath, remotePath);
        } else {
          rethrow;
        }
      }
      invalidateDirCacheForPath(client, remotePath);
    });
  }

  /// 一次 `PROPFIND` 读取整个远端目录，并做并发去重与短时缓存。
  Future<Map<String, RemoteFileStat>> listRemoteDir({
    required Client client,
    required String dir,
    bool forceRefresh = false,
  }) async {
    final normalizedDir = _normalizeDir(dir);
    final cacheKey = '${identityHashCode(client)}|$normalizedDir';

    if (!forceRefresh) {
      final cached = _dirCache[cacheKey];
      if (cached != null &&
          DateTime.now().difference(cached.cachedAt) <= dirCacheTtl) {
        return cached.entries;
      }
      final pending = _pendingDirReads[cacheKey];
      if (pending != null) return pending;
    }

    Future<Map<String, RemoteFileStat>> loadDir() async {
      try {
        final entries = await client.readDir(normalizedDir);
        final result = <String, RemoteFileStat>{};
        for (final entry in entries) {
          final name = _resolveEntryName(entry.name, entry.path);
          if (name == null || name.isEmpty) continue;
          result[name] = RemoteFileStat(
            eTag: entry.eTag,
            size: entry.size,
            modifiedAt: entry.mTime,
          );
        }
        _dirCache[cacheKey] = _DirCacheEntry(result, DateTime.now());
        return result;
      } catch (error) {
        if (isRemoteNotFound(error)) {
          const empty = <String, RemoteFileStat>{};
          _dirCache[cacheKey] = _DirCacheEntry(empty, DateTime.now());
          return empty;
        }
        rethrow;
      } finally {
        final _ = _pendingDirReads.remove(cacheKey);
      }
    }

    final future = loadDir();
    _pendingDirReads[cacheKey] = future;
    return future;
  }

  /// 预热同步根目录一次 `PROPFIND` 快照，让多包并行时共用同一份元数据。
  Future<void> prefetchRemoteRoot(WebDavConfig config) async {
    if (!config.enabled || !config.isConfigured) return;
    final client = clientFor(config);
    if (client == null) return;
    try {
      await listRemoteDir(
        client: client,
        dir: WebDavZipPaths.remoteRoot(config),
        forceRefresh: true,
      );
    } catch (_) {
      // 预热失败不阻断后续单独处理与精准报错
    }
  }

  void invalidateDirCacheForPath(Client client, String remotePath) {
    final parent = _parentDir(remotePath);
    final cacheKey = '${identityHashCode(client)}|$parent';
    _dirCache.remove(cacheKey);
  }

  Future<RemoteFileStat?> readRemoteStat({
    required Client client,
    required String remotePath,
    bool forceRefresh = false,
  }) async {
    final normalized = remotePath.replaceAll('\\', '/').replaceAll(RegExp(r'/+$'), '');
    final slash = normalized.lastIndexOf('/');
    final dir = slash <= 0 ? '/' : normalized.substring(0, slash);
    final name = slash < 0 ? normalized : normalized.substring(slash + 1);
    if (name.isEmpty) return null;
    final entries = await listRemoteDir(
      client: client,
      dir: dir,
      forceRefresh: forceRefresh,
    );
    return entries[name];
  }

  /// 读取远端文件的 Last-Modified；不存在则返回 null。
  Future<DateTime?> readRemoteModifiedAt({
    required Client client,
    required String remotePath,
  }) async {
    final stat = await readRemoteStat(client: client, remotePath: remotePath);
    return stat?.modifiedAt;
  }

  /// 下载固定名 zip 的完整字节；远端不存在返回 null。
  Future<Uint8List?> downloadBytes({
    required Client client,
    required String remotePath,
  }) {
    return _transferGate.run(() async {
      try {
        final bytes = await client.read(remotePath);
        if (bytes.isEmpty) {
          throw StateError(
            tr('远端压缩包为空：$remotePath', 'Remote archive is empty: $remotePath'),
          );
        }
        return Uint8List.fromList(bytes);
      } catch (error) {
        if (isRemoteNotFound(error)) return null;
        throw StateError(
          tr(
            '下载远端压缩包失败：$remotePath（$error）',
            'Failed to download remote archive: $remotePath ($error)',
          ),
        );
      }
    });
  }

  /// HTTP/WebDAV 的远端缺失；本机 [FileSystemException] 不算远端 404。
  @visibleForTesting
  static bool isRemoteNotFound(Object error) {
    if (error is io.FileSystemException) return false;
    final message = error.toString().toLowerCase();
    if (message.contains('pathnotfoundexception')) return false;
    if (message.contains('cannot open file')) return false;
    if (message.contains('cannot create file')) return false;
    if (message.contains('cannot delete file')) return false;
    if (RegExp(r'\b404\b').hasMatch(message)) return true;
    if (message.contains('not found')) return true;
    if (message.contains('no such file')) return true;
    return false;
  }

  Future<io.File> createTempFile(String prefix, String extension) async {
    return WritableTemp.createFile(prefix, extension);
  }

  static String _normalizeDir(String dir) {
    final cleaned = dir.replaceAll('\\', '/').replaceAll(RegExp(r'/+$'), '');
    return cleaned.isEmpty ? '/' : cleaned;
  }

  static String _parentDir(String remotePath) {
    final normalized = remotePath
        .replaceAll('\\', '/')
        .replaceAll(RegExp(r'/+$'), '');
    final slash = normalized.lastIndexOf('/');
    return slash <= 0 ? '/' : normalized.substring(0, slash);
  }

  static String? _parentCacheKey(Client client, String remotePath) {
    final idx = remotePath.lastIndexOf('/');
    if (idx <= 0) return null;
    final dir = remotePath.substring(0, idx);
    if (dir.isEmpty || dir == '/') return null;
    return '${identityHashCode(client)}|$dir';
  }

  static String? _resolveEntryName(String? entryName, String? entryPath) {
    if (entryName != null && entryName.isNotEmpty) return entryName;
    if (entryPath == null || entryPath.isEmpty) return null;
    final normalized = entryPath
        .replaceAll('\\', '/')
        .replaceAll(RegExp(r'/+$'), '');
    final slash = normalized.lastIndexOf('/');
    return slash < 0 ? normalized : normalized.substring(slash + 1);
  }

  static bool _looksLikeMissingParentDir(Object error) {
    final message = error.toString().toLowerCase();
    return message.contains('404') ||
        message.contains('409') ||
        message.contains('not found') ||
        message.contains('conflict');
  }
}

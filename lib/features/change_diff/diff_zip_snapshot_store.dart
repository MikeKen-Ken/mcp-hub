import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:archive/archive_io.dart';
import 'package:crypto/crypto.dart';

import '../../common/pruned_dir_walker.dart';
import '../../webdav/zip_directory_codec.dart';
import '../config_backup/config_backup.dart';

typedef ZipSnapshotEntryMeta = ({
  String normalizedKey,
  String rawEntryName,
  int sizeBytes,
  String sha256Hex,
});

typedef ZipSnapshotRawResult = ({
  String? exportedAtIso,
  List<ZipSnapshotEntryMeta> entries,
});

/// Owns ZIP snapshot metadata cache, bounded entry-bytes LRU cache, cache
/// invalidation generation, and local file stat+SHA-256 caching using top-level
/// isolate entry points so `this` is never captured into an isolate message.
class DiffZipSnapshotStore {
  static const int maxZipSnapshotCache = 8;
  static const int maxZipEntryCacheBytes = 16 * 1024 * 1024;
  static const int maxFileHashCacheEntries = 50000;

  final LinkedHashMap<String, ({int size, int mtimeMs, String sha256})>
  _fileHashCache = LinkedHashMap();
  final LinkedHashMap<
    String,
    ({
      int size,
      int mtimeMs,
      String? exportedAtIso,
      List<ZipSnapshotEntryMeta> entries,
    })
  >
  _zipSnapshotCache = LinkedHashMap();
  final LinkedHashMap<String, Uint8List> _zipEntryCache = LinkedHashMap();
  int _zipEntryCacheBytes = 0;
  int _zipCacheGen = 0;

  void invalidateZip(String zipPath) {
    _zipCacheGen++;
    _zipSnapshotCache.remove(zipPath);
    final prefix = '$zipPath|';
    final keysToRemove = [
      for (final key in _zipEntryCache.keys)
        if (key.startsWith(prefix)) key,
    ];
    for (final key in keysToRemove) {
      final removed = _zipEntryCache.remove(key);
      if (removed != null) _zipEntryCacheBytes -= removed.length;
    }
  }

  Future<
    ({
      ZipSnapshotRawResult raw,
      int cacheGen,
      int? fileSize,
      int? fileMtimeMs,
    })
  >
  readZipSnapshotMeta(String zipPath) async {
    int? fileSize;
    int? fileMtimeMs;
    try {
      final stat = await File(zipPath).stat();
      if (stat.type == FileSystemEntityType.file) {
        fileSize = stat.size;
        fileMtimeMs = stat.modified.millisecondsSinceEpoch;
      }
    } catch (_) {}

    ZipSnapshotRawResult? cachedRaw;
    if (fileSize != null && fileMtimeMs != null) {
      final cached = _zipSnapshotCache.remove(zipPath);
      if (cached != null &&
          cached.size == fileSize &&
          cached.mtimeMs == fileMtimeMs) {
        _zipSnapshotCache[zipPath] = cached;
        cachedRaw = (
          exportedAtIso: cached.exportedAtIso,
          entries: cached.entries,
        );
      }
    }
    final cacheGen = _zipCacheGen;
    final ZipSnapshotRawResult raw;
    if (cachedRaw != null) {
      raw = cachedRaw;
    } else {
      raw = await _runZipSnapshotIsolate(zipPath);
      if (cacheGen == _zipCacheGen && fileSize != null && fileMtimeMs != null) {
        _zipSnapshotCache[zipPath] = (
          size: fileSize,
          mtimeMs: fileMtimeMs,
          exportedAtIso: raw.exportedAtIso,
          entries: raw.entries,
        );
        while (_zipSnapshotCache.length > maxZipSnapshotCache) {
          _zipSnapshotCache.remove(_zipSnapshotCache.keys.first);
        }
      }
    }
    return (
      raw: raw,
      cacheGen: cacheGen,
      fileSize: fileSize,
      fileMtimeMs: fileMtimeMs,
    );
  }

  Future<Uint8List?> readZipEntryBytes({
    required String zipPath,
    required String rawEntryName,
    required int cacheGen,
    required int? fileSize,
    required int? fileMtimeMs,
  }) async {
    final canCache = fileSize != null && fileMtimeMs != null;
    final entryCacheKey = '$zipPath|$fileSize:$fileMtimeMs|$rawEntryName';
    if (canCache) {
      final hit = _zipEntryCache.remove(entryCacheKey);
      if (hit != null) {
        _zipEntryCache[entryCacheKey] = hit;
        return hit;
      }
    }
    final loaded = await _runReadSingleZipEntryIsolate(zipPath, rawEntryName);
    if (canCache &&
        cacheGen == _zipCacheGen &&
        loaded != null &&
        loaded.length <= maxZipEntryCacheBytes) {
      final prev = _zipEntryCache.remove(entryCacheKey);
      if (prev != null) _zipEntryCacheBytes -= prev.length;
      _zipEntryCache[entryCacheKey] = loaded;
      _zipEntryCacheBytes += loaded.length;
      while (_zipEntryCacheBytes > maxZipEntryCacheBytes &&
          _zipEntryCache.isNotEmpty) {
        final oldestKey = _zipEntryCache.keys.first;
        final removed = _zipEntryCache.remove(oldestKey);
        if (removed != null) _zipEntryCacheBytes -= removed.length;
      }
    }
    return loaded;
  }

  int get fileHashCacheLength => _fileHashCache.length;

  bool containsCachedFileHash(String path) => _fileHashCache.containsKey(path);

  ({int size, int mtimeMs, String sha256})? getCachedFileHash(String path) =>
      _fileHashCache[path];

  Map<String, ({int size, int mtimeMs})> snapshotKnownFileStats() => {
    for (final entry in _fileHashCache.entries)
      entry.key: (size: entry.value.size, mtimeMs: entry.value.mtimeMs),
  };

  void applyFileHashUpdates({
    required Map<String, ({int size, int mtimeMs, String sha256})> updated,
    Iterable<String> hits = const [],
    Iterable<String> missing = const [],
  }) {
    for (final path in missing) {
      _fileHashCache.remove(path);
    }
    for (final path in hits) {
      final existing = _fileHashCache.remove(path);
      if (existing != null) {
        _fileHashCache[path] = existing;
      }
    }
    for (final entry in updated.entries) {
      _fileHashCache.remove(entry.key);
      _fileHashCache[entry.key] = entry.value;
    }
    while (_fileHashCache.length > maxFileHashCacheEntries) {
      _fileHashCache.remove(_fileHashCache.keys.first);
    }
  }

  Future<Map<String, ({int size, int mtimeMs, String sha256})>>
  resolveLocalFileHashes(List<String> paths) async {
    if (paths.isEmpty) return const {};
    final knownEntries = <String, ({int size, int mtimeMs, String sha256})>{};
    for (final path in paths) {
      final cached = _fileHashCache.remove(path);
      if (cached != null) {
        _fileHashCache[path] = cached;
        knownEntries[path] = cached;
      }
    }
    final knownStats = <String, ({int size, int mtimeMs})>{
      for (final entry in knownEntries.entries)
        entry.key: (size: entry.value.size, mtimeMs: entry.value.mtimeMs),
    };
    final batchResult = await _runStatAndHashIsolate(paths, knownStats);
    final hits = [
      for (final path in knownEntries.keys)
        if (!batchResult.missing.contains(path) &&
            !batchResult.updated.containsKey(path))
          path,
    ];
    applyFileHashUpdates(
      updated: batchResult.updated,
      hits: hits,
      missing: batchResult.missing,
    );
    final resolved = <String, ({int size, int mtimeMs, String sha256})>{};
    for (final path in paths) {
      if (batchResult.missing.contains(path)) continue;
      final entry =
          batchResult.updated[path] ??
          _fileHashCache[path] ??
          knownEntries[path];
      if (entry != null) {
        resolved[path] = entry;
      }
    }
    return resolved;
  }
}

Future<ZipSnapshotRawResult> _runZipSnapshotIsolate(String zipPath) =>
    Isolate.run(() => _readZipSnapshotIsolate(zipPath));

Future<Uint8List?> _runReadSingleZipEntryIsolate(
  String zipPath,
  String rawEntryName,
) => Isolate.run(() => _readSingleZipEntryIsolate(zipPath, rawEntryName));

Future<
  ({
    Map<String, ({int size, int mtimeMs, String sha256})> updated,
    Set<String> missing,
  })
>
_runStatAndHashIsolate(
  List<String> paths,
  Map<String, ({int size, int mtimeMs})> knownStats,
) => Isolate.run(() => _statAndHashFilesBatchIsolate(paths, knownStats));

ZipSnapshotRawResult _readZipSnapshotIsolate(String zipPath) {
  final input = InputFileStream(zipPath);
  try {
    final archive = decodeZipSafe(input);
    if (archive.files.length > ZipDirectoryCodec.maxExtractEntries * 2) {
      throw const FormatException('Archive exceeds extraction safety limits');
    }
    String rootPrefix = '';
    String? exportedAtIso;
    for (final entry in archive.files) {
      if (!entry.isFile ||
          entry.isSymbolicLink ||
          (entry.mode & 0xf000) == 0xa000) {
        continue;
      }
      final normalized = entry.name.replaceAll('\\', '/');
      if (normalized == ConfigBackupManifest.fileName) {
        rootPrefix = '';
        try {
          final manifestBytes = readZipEntryBounded(entry, 1024 * 1024);
          final decoded = jsonDecode(utf8.decode(manifestBytes));
          if (decoded is Map<String, dynamic>) {
            exportedAtIso = decoded['exportedAt'] as String?;
          }
        } catch (_) {}
        break;
      }
      final parts = normalized.split('/');
      if (parts.length == 2 && parts[1] == ConfigBackupManifest.fileName) {
        final prefixSegments = safeZipRelativeSegments(parts[0]);
        if (prefixSegments == null) continue;
        rootPrefix = '${parts[0]}/';
        try {
          final manifestBytes = readZipEntryBounded(entry, 1024 * 1024);
          final decoded = jsonDecode(utf8.decode(manifestBytes));
          if (decoded is Map<String, dynamic>) {
            exportedAtIso = decoded['exportedAt'] as String?;
          }
        } catch (_) {}
        break;
      }
    }

    final entries = <ZipSnapshotEntryMeta>[];
    var totalBytes = 0;
    for (final entry in archive.files) {
      if (!entry.isFile ||
          entry.isSymbolicLink ||
          (entry.mode & 0xf000) == 0xa000) {
        continue;
      }
      var normalized = entry.name.replaceAll('\\', '/');
      if (rootPrefix.isNotEmpty) {
        if (!normalized.startsWith(rootPrefix)) continue;
        normalized = normalized.substring(rootPrefix.length);
      }
      final segments = safeZipRelativeSegments(normalized);
      if (segments == null) continue;
      normalized = segments.join('/');
      if (normalized == ConfigBackupManifest.fileName) continue;
      if (entry.size < 0 ||
          entries.length + 1 > ZipDirectoryCodec.maxExtractEntries ||
          totalBytes + entry.size > ZipDirectoryCodec.maxExtractTotalBytes) {
        throw const FormatException('Archive exceeds extraction safety limits');
      }
      final remaining = ZipDirectoryCodec.maxExtractTotalBytes - totalBytes;
      final data = readZipEntryBounded(entry, remaining);
      totalBytes += data.length;
      if (totalBytes > ZipDirectoryCodec.maxExtractTotalBytes) {
        throw const FormatException('Archive exceeds extraction safety limits');
      }
      entries.add((
        normalizedKey: normalized,
        rawEntryName: entry.name,
        sizeBytes: data.length,
        sha256Hex: sha256.convert(data).toString(),
      ));
    }
    return (exportedAtIso: exportedAtIso, entries: entries);
  } finally {
    input.closeSync();
  }
}

Uint8List? _readSingleZipEntryIsolate(String zipPath, String rawEntryName) {
  final file = File(zipPath);
  if (!file.existsSync()) return null;
  final input = InputFileStream(zipPath);
  try {
    final archive = decodeZipSafe(input);
    for (final entry in archive.files) {
      if (!entry.isFile ||
          entry.isSymbolicLink ||
          (entry.mode & 0xf000) == 0xa000) {
        continue;
      }
      if (entry.name == rawEntryName) {
        return readZipEntryBounded(
          entry,
          ZipDirectoryCodec.maxExtractTotalBytes,
        );
      }
    }
    return null;
  } catch (_) {
    return null;
  } finally {
    input.closeSync();
  }
}

({
  Map<String, ({int size, int mtimeMs, String sha256})> updated,
  Set<String> missing,
})
_statAndHashFilesBatchIsolate(
  List<String> paths,
  Map<String, ({int size, int mtimeMs})> knownStats,
) {
  final updated = <String, ({int size, int mtimeMs, String sha256})>{};
  final missing = <String>{};
  final stats = PrunedDirWalker.statFilesBatchSync(paths);
  for (final path in paths) {
    final stat = stats[path];
    if (stat == null) {
      missing.add(path);
      continue;
    }
    final known = knownStats[path];
    if (known != null &&
        known.size == stat.size &&
        known.mtimeMs == stat.mtimeMs) {
      continue;
    }
    try {
      final bytes = File(path).readAsBytesSync();
      updated[path] = (
        size: stat.size,
        mtimeMs: stat.mtimeMs,
        sha256: sha256.convert(bytes).toString(),
      );
    } catch (_) {
      missing.add(path);
    }
  }
  return (updated: updated, missing: missing);
}

import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:path/path.dart' as p;

import '../common/resilient_file_ops.dart';
import '../common/sync_pack_filter.dart';
import '../common/writable_temp.dart';
import 'zip_package_meta.dart';

/// 待打包或参与内容哈希计算的单个条目（仅包含可跨 Isolate 传递的原始数据）。
class ZipSourceEntry {
  const ZipSourceEntry({
    required this.relativePath,
    this.filePath,
    this.bytes,
  }) : assert(
         (filePath != null) != (bytes != null),
         'Specify exactly one of filePath or bytes',
       );

  final String relativePath;
  final String? filePath;
  final Uint8List? bytes;
}

class ZipPackResult {
  const ZipPackResult({required this.bytes, required this.fileCount});

  final Uint8List bytes;
  final int fileCount;
}

class ZipExtractResult {
  const ZipExtractResult({required this.fileCount, this.meta, this.dirHash});

  final int fileCount;
  final ZipPackageMeta? meta;

  /// Optional canonical SHA-256 over extracted files matching
  /// [computeEntriesHash] when requested via `computeDirHash: true`.
  final String? dirHash;
}

/// 目录 ↔ zip（条目路径相对根目录，不含外层文件夹名）。
class ZipDirectoryCodec {
  const ZipDirectoryCodec();

  static const int maxExtractEntries = 30000;
  static const int maxExtractTotalBytes = 256 * 1024 * 1024;

  Future<List<ZipSourceEntry>> collectDirectoryEntries({
    required String sourceDir,
    bool skipDotEntries = true,
    bool useSyncPackFilter = false,
    bool Function(String relativePosixPath)? shouldSkip,
  }) async {
    final entries = <ZipSourceEntry>[];
    final source = Directory(sourceDir);
    if (!await source.exists()) return entries;
    final rootScope = useSyncPackFilter
        ? await const SyncIgnoreScope.empty().enterDirectory(source, '')
        : const SyncIgnoreScope.empty();
    await _walkDirectory(
      dir: source,
      relPrefix: '',
      skipDotEntries: skipDotEntries,
      useSyncPackFilter: useSyncPackFilter,
      shouldSkip: shouldSkip,
      ignoreScope: rootScope,
      entries: entries,
    );
    entries.sort((a, b) => a.relativePath.compareTo(b.relativePath));
    return entries;
  }

  Future<void> _walkDirectory({
    required Directory dir,
    required String relPrefix,
    required bool skipDotEntries,
    required bool useSyncPackFilter,
    required bool Function(String relativePosixPath)? shouldSkip,
    required SyncIgnoreScope ignoreScope,
    required List<ZipSourceEntry> entries,
  }) async {
    await for (final entity in dir.list(followLinks: false)) {
      if (entity is Link) continue;
      final name = p.basename(entity.path);
      final relPosix = relPrefix.isEmpty ? name : '$relPrefix/$name';

      if (entity is Directory) {
        if (skipDotEntries && name.startsWith('.')) continue;
        if (useSyncPackFilter && SyncPackFilter.shouldSkipSegment(name)) {
          continue;
        }
        if (shouldSkip != null && shouldSkip(relPosix)) continue;
        if (useSyncPackFilter &&
            ignoreScope.matches(relPosix, isDirectory: true)) {
          continue;
        }
        final childScope = useSyncPackFilter
            ? await ignoreScope.enterDirectory(entity, relPosix)
            : ignoreScope;
        await _walkDirectory(
          dir: entity,
          relPrefix: relPosix,
          skipDotEntries: skipDotEntries,
          useSyncPackFilter: useSyncPackFilter,
          shouldSkip: shouldSkip,
          ignoreScope: childScope,
          entries: entries,
        );
      } else if (entity is File) {
        final allowSyncIgnore =
            useSyncPackFilter && SyncPackFilter.isAllowedDotEntry(name);
        if (skipDotEntries && name.startsWith('.') && !allowSyncIgnore) {
          continue;
        }
        if (ZipPackageMeta.isReservedEntry(relPosix)) continue;
        if (useSyncPackFilter && !allowSyncIgnore) {
          if (SyncPackFilter.shouldSkipFileName(name)) continue;
          if (ignoreScope.matches(relPosix, isDirectory: false)) continue;
        }
        if (shouldSkip != null && shouldSkip(relPosix)) continue;
        entries.add(ZipSourceEntry(relativePath: relPosix, filePath: entity.path));
      }
    }
  }

  Future<String> computeEntriesHash(List<ZipSourceEntry> entries) {
    final sorted = List<ZipSourceEntry>.from(entries)
      ..sort((a, b) => a.relativePath.compareTo(b.relativePath));
    final payload = [
      for (final entry in sorted)
        (
          rel: entry.relativePath,
          filePath: entry.filePath,
          bytes: entry.bytes,
        ),
    ];
    return Isolate.run(() => _computeEntriesHashIsolate(payload));
  }

  Future<ZipPackResult> packEntriesToBytes({
    required List<ZipSourceEntry> entries,
    Map<String, List<int>> extraEntries = const {},
  }) async {
    final payload = [
      for (final entry in entries)
        (
          rel: entry.relativePath,
          filePath: entry.filePath,
          bytes: entry.bytes,
        ),
    ];
    final extras = [
      for (final extra in extraEntries.entries)
        (rel: extra.key, bytes: Uint8List.fromList(extra.value)),
    ];
    final encoded = await Isolate.run(
      () => _packEntriesIsolate(payload, extras),
    );
    return ZipPackResult(bytes: encoded, fileCount: entries.length);
  }

  Future<ZipPackResult> packDirectoryToBytes({
    required String sourceDir,
    bool skipDotEntries = true,
    bool useSyncPackFilter = false,
    bool Function(String relativePosixPath)? shouldSkip,
    Map<String, List<int>> extraEntries = const {},
  }) async {
    final entries = await collectDirectoryEntries(
      sourceDir: sourceDir,
      skipDotEntries: skipDotEntries,
      useSyncPackFilter: useSyncPackFilter,
      shouldSkip: shouldSkip,
    );
    return packEntriesToBytes(entries: entries, extraEntries: extraEntries);
  }

  Future<void> packDirectory({
    required String sourceDir,
    required String zipPath,
    bool skipDotEntries = true,
    bool useSyncPackFilter = false,
    bool Function(String relativePosixPath)? shouldSkip,
    Map<String, List<int>> extraEntries = const {},
  }) async {
    final packed = await packDirectoryToBytes(
      sourceDir: sourceDir,
      skipDotEntries: skipDotEntries,
      useSyncPackFilter: useSyncPackFilter,
      shouldSkip: shouldSkip,
      extraEntries: extraEntries,
    );
    final out = File(zipPath);
    await out.parent.create(recursive: true);
    if (await out.exists()) await out.delete();
    await out.writeAsBytes(packed.bytes, flush: false);
  }

  Future<ZipPackageMeta?> readPackageMeta(String zipPath) async {
    final zipFile = File(zipPath);
    if (!await zipFile.exists()) return null;
    return ZipPackageMeta.fromArchiveBytes(await zipFile.readAsBytes());
  }

  Future<int> extractTo({
    required String zipPath,
    required String targetDir,
    bool wipeTarget = false,
    bool skipDotEntries = true,
  }) async {
    final zipFile = File(zipPath);
    if (!await zipFile.exists()) {
      throw StateError('Archive does not exist: $zipPath');
    }
    return extractBytes(
      zipBytes: await zipFile.readAsBytes(),
      targetDir: targetDir,
      wipeTarget: wipeTarget,
      skipDotEntries: skipDotEntries,
    );
  }

  /// 单次解码 zip 字节并同时提取 [ZipPackageMeta] 与文件内容。
  ///
  /// 当 `wipeTarget` 为 true 时先在隔离暂存目录完整解压成功后再替换目标目录，
  /// 避免损坏压缩包导致原有目录被提前清空。
  Future<ZipExtractResult> extractBytesWithMeta({
    required List<int> zipBytes,
    required String targetDir,
    bool wipeTarget = false,
    bool skipDotEntries = true,
    bool computeDirHash = false,
    bool useSyncPackFilterForHash = false,
    @visibleForTesting int maxEntries = maxExtractEntries,
    @visibleForTesting int maxTotalBytes = maxExtractTotalBytes,
  }) async {
    if (zipBytes.isEmpty) {
      throw StateError('Archive is empty and cannot be extracted');
    }
    final raw = zipBytes is Uint8List ? zipBytes : Uint8List.fromList(zipBytes);

    if (wipeTarget) {
      final target = Directory(targetDir);
      if (FileSystemEntity.isLinkSync(target.path)) {
        throw FormatException('Linked destination: ${target.path}');
      }
      await target.parent.create(recursive: true);
      final suffix =
          '${DateTime.now().microsecondsSinceEpoch}_${Random().nextInt(1 << 30)}';
      Directory staging;
      try {
        staging = Directory(p.join(target.parent.path, '.mcp_hub_extract_$suffix'))
          ..createSync(recursive: true);
      } on FileSystemException {
        staging = await WritableTemp.createDir('mcp_hub_extract');
      }
      Directory? bak;
      try {
        final result = await Isolate.run(
          () => _decodeAndWriteZipIsolate(
            raw,
            staging.path,
            skipDotEntries,
            maxEntries: maxEntries,
            maxTotalBytes: maxTotalBytes,
            computeDirHash: computeDirHash,
            useSyncPackFilterForHash: useSyncPackFilterForHash,
          ),
        );
        final targetExists = await target.exists();
        if (targetExists) {
          bak = Directory(p.join(target.parent.path, '.mcp_hub_bak_$suffix'));
          await ResilientFileOps.withLockRetry(
            () => target.rename(bak!.path),
            delaysMs: ResilientFileOps.fastLockRetryDelaysMs,
          );
        }
        try {
          await ResilientFileOps.withLockRetry(
            () => staging.rename(target.path),
            delaysMs: ResilientFileOps.fastLockRetryDelaysMs,
          );
        } on FileSystemException {
          try {
            await Isolate.run(
              () => _copyDirectoryTreeSync(staging.path, target.path),
            );
          } catch (_) {
            if (bak != null && await bak.exists()) {
              try {
                if (await target.exists()) {
                  await ResilientFileOps.deleteEntityResilient(
                    target,
                    delaysMs: ResilientFileOps.fastLockRetryDelaysMs,
                  );
                }
                await bak.rename(target.path);
              } catch (_) {}
            }
            rethrow;
          }
        }
        if (bak != null && await bak.exists()) {
          try {
            await ResilientFileOps.deleteEntityResilient(
              bak,
              delaysMs: ResilientFileOps.fastLockRetryDelaysMs,
            );
          } catch (_) {}
        }
        return ZipExtractResult(
          fileCount: result.fileCount,
          meta: _metaFromIso(result.uploadedAtIso),
          dirHash: result.dirHash,
        );
      } finally {
        try {
          if (await staging.exists()) {
            await ResilientFileOps.deleteEntityResilient(
              staging,
              delaysMs: ResilientFileOps.fastLockRetryDelaysMs,
            );
          }
        } catch (_) {}
      }
    }

    await Directory(targetDir).create(recursive: true);
    final result = await Isolate.run(
      () => _decodeAndWriteZipIsolate(
        raw,
        targetDir,
        skipDotEntries,
        maxEntries: maxEntries,
        maxTotalBytes: maxTotalBytes,
        computeDirHash: computeDirHash,
        useSyncPackFilterForHash: useSyncPackFilterForHash,
      ),
    );
    return ZipExtractResult(
      fileCount: result.fileCount,
      meta: _metaFromIso(result.uploadedAtIso),
      dirHash: result.dirHash,
    );
  }

  /// 用已经在内存里的固定名 zip 字节解压，避免再打开临时文件。
  Future<int> extractBytes({
    required List<int> zipBytes,
    required String targetDir,
    bool wipeTarget = false,
    bool skipDotEntries = true,
    @visibleForTesting int maxEntries = maxExtractEntries,
    @visibleForTesting int maxTotalBytes = maxExtractTotalBytes,
  }) async {
    final res = await extractBytesWithMeta(
      zipBytes: zipBytes,
      targetDir: targetDir,
      wipeTarget: wipeTarget,
      skipDotEntries: skipDotEntries,
      maxEntries: maxEntries,
      maxTotalBytes: maxTotalBytes,
    );
    return res.fileCount;
  }

void _copyDirectoryTreeSync(String srcDir, String dstDir) {
  final src = Directory(srcDir);
  if (FileSystemEntity.isLinkSync(dstDir)) {
    throw FormatException('Linked destination: $dstDir');
  }
  final dstType = FileSystemEntity.typeSync(dstDir, followLinks: false);
  if (dstType == FileSystemEntityType.file) {
    ResilientFileOps.deleteEntityResilientSync(File(dstDir));
  }
  Directory(dstDir).createSync(recursive: true);
  for (final entity in src.listSync(followLinks: false)) {
    if (entity is Link) continue;
    final name = p.basename(entity.path);
    final destPath = p.join(dstDir, name);
    ResilientFileOps.assertNoSymlinkBetweenSync(
      rootDir: dstDir,
      targetPath: destPath,
    );
    if (entity is Directory) {
      _copyDirectoryTreeSync(entity.path, destPath);
    } else if (entity is File) {
      ResilientFileOps.copyFileIfChangedSync(entity, File(destPath));
    }
  }
}

  static bool _hasDotSegment(String relativePosixOrOs) {
    return SyncPackFilter.hasDisallowedDotSegment(
      relativePosixOrOs,
      allowSyncIgnoreFile: true,
    );
  }

  static ZipPackageMeta? _metaFromIso(String? iso) {
    if (iso == null) return null;
    final parsed = DateTime.tryParse(iso);
    return ZipPackageMeta(
      uploadedAt: parsed ?? DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
    );
  }

  Future<Uint8List> packJsonEntry({
    required String entryName,
    required List<int> jsonUtf8,
  }) async {
    final raw = jsonUtf8 is Uint8List ? jsonUtf8 : Uint8List.fromList(jsonUtf8);
    return Isolate.run(() {
      final archive = Archive()
        ..addFile(ArchiveFile(entryName, raw.length, raw));
      return ZipEncoder().encodeBytes(archive, level: DeflateLevel.bestSpeed);
    });
  }
}

String _computeEntriesHashIsolate(
  List<({String rel, String? filePath, Uint8List? bytes})> entries,
) {
  final out = AccumulatorSink<Digest>();
  final input = sha256.startChunkedConversion(out);
  for (final entry in entries) {
    final pathBytes = utf8.encode(entry.rel);
    input.add(_int32Be(pathBytes.length));
    input.add(pathBytes);
    final content = entry.bytes ?? File(entry.filePath!).readAsBytesSync();
    input.add(_int32Be(content.length));
    input.add(content);
  }
  input.close();
  return out.events.single.toString();
}

Uint8List _int32Be(int value) {
  final data = ByteData(4)..setInt32(0, value);
  return data.buffer.asUint8List();
}

Uint8List _packEntriesIsolate(
  List<({String rel, String? filePath, Uint8List? bytes})> entries,
  List<({String rel, Uint8List bytes})> extras,
) {
  final archive = Archive();
  for (final entry in entries) {
    final data = entry.bytes ?? File(entry.filePath!).readAsBytesSync();
    archive.addFile(ArchiveFile(entry.rel, data.length, data));
  }
  for (final extra in extras) {
    archive.addFile(ArchiveFile(extra.rel, extra.bytes.length, extra.bytes));
  }
  if (archive.files.isEmpty) {
    archive.addFile(ArchiveFile('.keep', 0, <int>[]));
  }
  return ZipEncoder().encodeBytes(archive, level: DeflateLevel.bestSpeed);
}

List<String>? safeZipRelativeSegments(String rawName) =>
    _safeZipRelativeSegments(rawName);

List<String>? _safeZipRelativeSegments(String rawName) {
  final normalized = rawName.replaceAll('\\', '/');
  if (normalized.isEmpty || normalized.startsWith('/')) return null;
  for (var i = 0; i < normalized.length; i++) {
    if (normalized.codeUnitAt(i) < 32) return null;
  }
  final segments = normalized.split('/');
  if (segments.isEmpty) return null;
  for (final seg in segments) {
    if (seg.isEmpty || seg == '.' || seg == '..' || seg.contains(':')) {
      return null;
    }
  }
  return segments;
}

/// Single-pass safe ZIP decoder built directly from [ZipDirectory] so UNIX
/// symlink payloads are never decompressed into memory before inspection.
Archive decodeZipSafe(
  InputStream input, {
  int maxEntries = ZipDirectoryCodec.maxExtractEntries * 2,
  int maxTotalBytes = ZipDirectoryCodec.maxExtractTotalBytes,
  bool rejectSymlinks = false,
}) {
  final directory = ZipDirectory()..read(input);
  if (directory.fileHeaders.length > maxEntries) {
    throw const FormatException('Archive exceeds extraction safety limits');
  }
  final archive = Archive();
  var declaredTotal = 0;
  for (final zfh in directory.fileHeaders) {
    if (zfh.uncompressedSize < 0) {
      throw const FormatException('Archive exceeds extraction safety limits');
    }
    final entryMode = zfh.externalFileAttributes >> 16;
    final isUnixSymlink =
        (zfh.versionMadeBy >> 8) == 3 && (entryMode & 0xf000) == 0xa000;
    if (isUnixSymlink) {
      if (rejectSymlinks) {
        throw FormatException(
          'Archive contains unsupported symlink entry: ${zfh.filename}',
        );
      }
      continue;
    }
    declaredTotal += zfh.uncompressedSize;
    if (declaredTotal > maxTotalBytes) {
      throw const FormatException('Archive exceeds extraction safety limits');
    }
    final zf = zfh.file;
    if (zf == null) continue;
    final isDirectory =
        zf.filename.endsWith('/') || zf.filename.endsWith('\\');
    if (archive.find(zf.filename) != null) continue;
    final entry = isDirectory
        ? ArchiveFile.directory(zf.filename)
        : ArchiveFile.file(zf.filename, zf.uncompressedSize, zf);
    entry
      ..compression = zf.compressionMethod
      ..mode = entryMode
      ..crc32 = zf.crc32
      ..lastModTime = zf.lastModFileDate << 16 | zf.lastModFileTime;
    archive.add(entry);
  }
  return archive;
}

/// Streams a zip entry into an in-memory buffer while enforcing [maxBytes].
Uint8List readZipEntryBounded(ArchiveFile entry, int maxBytes) {
  if (entry.size < 0 || entry.size > maxBytes) {
    throw const FormatException('Archive exceeds extraction safety limits');
  }
  final out = BoundedOutputStream(maxBytes: maxBytes);
  entry.writeContent(out, freeMemory: true);
  return Uint8List.fromList(out.getBytes());
}

/// [OutputMemoryStream] that aborts immediately if written bytes exceed [maxBytes].
class BoundedOutputStream extends OutputMemoryStream {
  BoundedOutputStream({required this.maxBytes});

  final int maxBytes;

  void _ensureCapacity(int incoming) {
    if (incoming < 0 || length + incoming > maxBytes) {
      throw const FormatException('Archive exceeds extraction safety limits');
    }
  }

  @override
  void writeByte(int value) {
    _ensureCapacity(1);
    super.writeByte(value);
  }

  @override
  void writeBytes(List<int> bytes, {int? length}) {
    final count = length ?? bytes.length;
    _ensureCapacity(count);
    super.writeBytes(bytes, length: count);
  }

  @override
  void writeStream(InputStream stream) {
    _ensureCapacity(stream.length);
    super.writeStream(stream);
  }
}

({int fileCount, String? uploadedAtIso, String? dirHash})
_decodeAndWriteZipIsolate(
  Uint8List zipBytes,
  String destinationDir,
  bool skipDotEntries, {
  required int maxEntries,
  required int maxTotalBytes,
  required bool computeDirHash,
  required bool useSyncPackFilterForHash,
}) {
  if (FileSystemEntity.isLinkSync(destinationDir)) {
    throw FormatException('Linked destination: $destinationDir');
  }
  final input = InputMemoryStream(zipBytes);
  final archive = decodeZipSafe(
    input,
    maxEntries: maxEntries * 2,
    maxTotalBytes: maxTotalBytes + 64 * 1024,
    rejectSymlinks: false,
  );
  if (archive.files.length > maxEntries * 2) {
    throw const FormatException('Archive exceeds extraction safety limits');
  }
  final hasAnyFile = archive.files.any((entry) => entry.isFile);
  if (!hasAnyFile) {
    throw StateError('Invalid or empty zip archive (no file entries found)');
  }

  final canonicalRoot = p.canonicalize(destinationDir);
  String? uploadedAtIso;
  var files = 0;
  var totalBytes = 0;
  final createdDirs = <String>{};
  final hashByRel = computeDirHash ? <String, Uint8List>{} : null;

  for (final entry in archive.files) {
    if (!entry.isFile || entry.isSymbolicLink || (entry.mode & 0xf000) == 0xa000) {
      continue;
    }
    final rawRel = entry.name.replaceAll('\\', '/');
    if (rawRel == ZipPackageMeta.entryName ||
        rawRel.endsWith('/${ZipPackageMeta.entryName}')) {
      try {
        final metaBytes = readZipEntryBounded(entry, 64 * 1024);
        final decoded = jsonDecode(utf8.decode(metaBytes));
        if (decoded is Map) {
          uploadedAtIso = decoded['uploadedAt'] as String? ?? '';
        }
      } catch (_) {}
      continue;
    }
    final segments = _safeZipRelativeSegments(entry.name);
    if (segments == null) continue;
    final rel = segments.join('/');
    if (ZipPackageMeta.isReservedEntry(rel)) continue;
    if (skipDotEntries && ZipDirectoryCodec._hasDotSegment(rel)) continue;

    final dest = File(p.joinAll([destinationDir, ...segments]));
    ResilientFileOps.assertNoSymlinkBetweenSync(
      rootDir: destinationDir,
      targetPath: dest.path,
    );
    if (!p.isWithin(canonicalRoot, p.canonicalize(dest.path))) continue;
    if (entry.size < 0 ||
        files + 1 > maxEntries ||
        totalBytes + entry.size > maxTotalBytes) {
      throw const FormatException('Archive exceeds extraction safety limits');
    }
    final remaining = maxTotalBytes - totalBytes;
    final content = readZipEntryBounded(entry, remaining);
    totalBytes += content.length;
    if (totalBytes > maxTotalBytes) {
      throw const FormatException('Archive exceeds extraction safety limits');
    }
    final destType = FileSystemEntity.typeSync(dest.path, followLinks: false);
    if (destType == FileSystemEntityType.directory) {
      ResilientFileOps.deleteEntityResilientSync(Directory(dest.path));
    }
    final parentPath = dest.parent.path;
    if (createdDirs.add(parentPath)) {
      dest.parent.createSync(recursive: true);
    }
    dest.writeAsBytesSync(content, flush: false);
    hashByRel?[rel] = content;
    files += 1;
  }

  String? dirHash;
  if (hashByRel != null) {
    final hashEntries = [
      for (final item in hashByRel.entries) (rel: item.key, bytes: item.value),
    ];
    final filtered = useSyncPackFilterForHash
        ? _filterExtractedForHash(
            destinationDir,
            hashEntries,
            skipDotEntries: skipDotEntries,
          )
        : hashEntries;
    filtered.sort((a, b) => a.rel.compareTo(b.rel));
    final out = AccumulatorSink<Digest>();
    final sink = sha256.startChunkedConversion(out);
    for (final item in filtered) {
      final pathBytes = utf8.encode(item.rel);
      sink.add(_int32Be(pathBytes.length));
      sink.add(pathBytes);
      sink.add(_int32Be(item.bytes.length));
      sink.add(item.bytes);
    }
    sink.close();
    dirHash = out.events.single.toString();
  }

  return (fileCount: files, uploadedAtIso: uploadedAtIso, dirHash: dirHash);
}

List<({String rel, Uint8List bytes})> _filterExtractedForHash(
  String rootDir,
  List<({String rel, Uint8List bytes})> entries, {
  required bool skipDotEntries,
}) {
  final scopeCache = <String, SyncIgnoreScope>{
    '': const SyncIgnoreScope.empty().enterDirectorySync(Directory(rootDir), ''),
  };

  SyncIgnoreScope scopeForDir(String dirRel) {
    final existing = scopeCache[dirRel];
    if (existing != null) return existing;
    final parentDir = dirRel.contains('/')
        ? dirRel.substring(0, dirRel.lastIndexOf('/'))
        : '';
    final parentScope = scopeForDir(parentDir);
    final osDir = p.joinAll([rootDir, ...dirRel.split('/')]);
    final next = parentScope.enterDirectorySync(Directory(osDir), dirRel);
    scopeCache[dirRel] = next;
    return next;
  }

  final kept = <({String rel, Uint8List bytes})>[];
  for (final item in entries) {
    final parts = item.rel.split('/');
    var skip = false;
    var prefix = '';
    for (var i = 0; i < parts.length - 1; i++) {
      final seg = parts[i];
      final parentDir = prefix;
      prefix = prefix.isEmpty ? seg : '$prefix/$seg';
      if (skipDotEntries && seg.startsWith('.')) {
        skip = true;
        break;
      }
      if (SyncPackFilter.shouldSkipSegment(seg)) {
        skip = true;
        break;
      }
      if (scopeForDir(parentDir).matches(prefix, isDirectory: true)) {
        skip = true;
        break;
      }
    }
    if (skip) continue;
    final name = parts.last;
    final allowSyncIgnore = SyncPackFilter.isAllowedDotEntry(name);
    if (skipDotEntries && name.startsWith('.') && !allowSyncIgnore) continue;
    if (!allowSyncIgnore) {
      if (SyncPackFilter.shouldSkipFileName(name)) continue;
      final dirRel = parts.length == 1
          ? ''
          : parts.sublist(0, parts.length - 1).join('/');
      if (scopeForDir(dirRel).matches(item.rel, isDirectory: false)) continue;
    }
    kept.add(item);
  }
  return kept;
}

class AccumulatorSink<T> implements Sink<T> {
  final List<T> events = [];

  @override
  void add(T event) => events.add(event);

  @override
  void close() {}
}

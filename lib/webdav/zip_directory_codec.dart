import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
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
  const ZipExtractResult({required this.fileCount, this.meta});

  final int fileCount;
  final ZipPackageMeta? meta;
}

/// 目录 ↔ zip（条目路径相对根目录，不含外层文件夹名）。
class ZipDirectoryCodec {
  const ZipDirectoryCodec();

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
  }) async {
    if (zipBytes.isEmpty) {
      throw StateError('Archive is empty and cannot be extracted');
    }
    final raw = zipBytes is Uint8List ? zipBytes : Uint8List.fromList(zipBytes);

    if (wipeTarget) {
      final staging = await WritableTemp.createDir('mcp_hub_extract');
      try {
        final result = await Isolate.run(
          () => _decodeAndWriteZipIsolate(raw, staging.path, skipDotEntries),
        );
        final target = Directory(targetDir);
        await target.parent.create(recursive: true);
        if (await target.exists()) {
          await ResilientFileOps.deleteEntityResilient(target);
        }
        try {
          await ResilientFileOps.withLockRetry(
            () => staging.rename(target.path),
            delaysMs: ResilientFileOps.fastLockRetryDelaysMs,
          );
        } on FileSystemException {
          await Isolate.run(
            () => _copyDirectoryTreeSync(staging.path, target.path),
          );
        }
        return ZipExtractResult(
          fileCount: result.fileCount,
          meta: _metaFromIso(result.uploadedAtIso),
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
      () => _decodeAndWriteZipIsolate(raw, targetDir, skipDotEntries),
    );
    return ZipExtractResult(
      fileCount: result.fileCount,
      meta: _metaFromIso(result.uploadedAtIso),
    );
  }

  /// 用已经在内存里的固定名 zip 字节解压，避免再打开临时文件。
  Future<int> extractBytes({
    required List<int> zipBytes,
    required String targetDir,
    bool wipeTarget = false,
    bool skipDotEntries = true,
  }) async {
    final res = await extractBytesWithMeta(
      zipBytes: zipBytes,
      targetDir: targetDir,
      wipeTarget: wipeTarget,
      skipDotEntries: skipDotEntries,
    );
    return res.fileCount;
  }

void _copyDirectoryTreeSync(String srcDir, String dstDir) {
  final src = Directory(srcDir);
  Directory(dstDir).createSync(recursive: true);
  for (final entity in src.listSync(followLinks: false)) {
    final name = p.basename(entity.path);
    final destPath = p.join(dstDir, name);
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

({int fileCount, String? uploadedAtIso}) _decodeAndWriteZipIsolate(
  Uint8List zipBytes,
  String destinationDir,
  bool skipDotEntries,
) {
  final archive = ZipDecoder().decodeBytes(zipBytes);
  final hasAnyFile = archive.files.any((entry) => entry.isFile);
  if (!hasAnyFile) {
    throw StateError('Invalid or empty zip archive (no file entries found)');
  }

  String? uploadedAtIso;
  var files = 0;
  final createdDirs = <String>{};

  for (final entry in archive.files) {
    if (!entry.isFile) continue;
    final rel = entry.name.replaceAll('\\', '/');
    if (rel == ZipPackageMeta.entryName ||
        rel.endsWith('/${ZipPackageMeta.entryName}')) {
      try {
        final decoded = jsonDecode(utf8.decode(entry.content as List<int>));
        if (decoded is Map) {
          uploadedAtIso = decoded['uploadedAt'] as String? ?? '';
        }
      } catch (_) {}
      continue;
    }
    if (rel.contains('..')) continue;
    if (ZipPackageMeta.isReservedEntry(rel)) continue;
    if (skipDotEntries && ZipDirectoryCodec._hasDotSegment(rel)) continue;

    final dest = File(p.joinAll([destinationDir, ...rel.split('/')]));
    final parentPath = dest.parent.path;
    if (createdDirs.add(parentPath)) {
      dest.parent.createSync(recursive: true);
    }
    dest.writeAsBytesSync(entry.content as List<int>, flush: false);
    files += 1;
  }

  return (fileCount: files, uploadedAtIso: uploadedAtIso);
}

class AccumulatorSink<T> implements Sink<T> {
  final List<T> events = [];

  @override
  void add(T event) => events.add(event);

  @override
  void close() {}
}

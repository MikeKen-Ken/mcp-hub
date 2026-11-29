import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:path/path.dart' as p;

import '../common/writable_temp.dart';
import 'zip_package_meta.dart';

/// 目录 ↔ zip（条目路径相对根目录，不含外层文件夹名）。
class ZipDirectoryCodec {
  const ZipDirectoryCodec();

  Future<void> packDirectory({
    required String sourceDir,
    required String zipPath,
    bool skipDotEntries = true,
    bool Function(String relativePosixPath)? shouldSkip,
    Map<String, List<int>> extraEntries = const {},
  }) async {
    final archive = Archive();
    final source = Directory(sourceDir);
    if (await source.exists()) {
      await for (final entity in source.list(
        recursive: true,
        followLinks: false,
      )) {
        if (entity is! File) continue;
        final rel = p.posix.joinAll(
          p.split(p.relative(entity.path, from: source.path)),
        );
        if (skipDotEntries && _hasDotSegment(rel)) continue;
        if (ZipPackageMeta.isReservedEntry(rel)) continue;
        if (shouldSkip != null && shouldSkip(rel)) continue;
        final data = await entity.readAsBytes();
        archive.addFile(ArchiveFile(rel, data.length, data));
      }
    }
    for (final extra in extraEntries.entries) {
      archive.addFile(ArchiveFile(extra.key, extra.value.length, extra.value));
    }
    if (archive.files.isEmpty) {
      archive.addFile(ArchiveFile('.keep', 0, <int>[]));
    }

    final out = File(zipPath);
    await out.parent.create(recursive: true);
    if (await out.exists()) await out.delete();
    final encoded = ZipEncoder().encode(archive);
    await out.writeAsBytes(encoded, flush: true);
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

  /// 用已经在内存里的固定名 zip 字节解压，避免再打开临时文件。
  ///
  /// 先完整解码并落盘到临时暂存目录，确认无异常后再替换目标目录，
  /// 避免损坏压缩包导致原有目录被提前清空。
  Future<int> extractBytes({
    required List<int> zipBytes,
    required String targetDir,
    bool wipeTarget = false,
    bool skipDotEntries = true,
  }) async {
    if (zipBytes.isEmpty) {
      throw StateError('Archive is empty and cannot be extracted');
    }
    final archive = ZipDecoder().decodeBytes(zipBytes);
    final hasAnyFile = archive.files.any((entry) => entry.isFile);
    if (!hasAnyFile) {
      throw StateError('Invalid or empty zip archive (no file entries found)');
    }
    if (wipeTarget) {
      final staging = await WritableTemp.createDir('mcp_hub_extract');
      try {
        final files = await _writeArchiveEntries(
          archive: archive,
          destinationDir: staging.path,
          skipDotEntries: skipDotEntries,
        );
        final target = Directory(targetDir);
        await target.parent.create(recursive: true);
        if (await target.exists()) {
          await target.delete(recursive: true);
        }
        try {
          await staging.rename(target.path);
        } on FileSystemException {
          await _copyDirectoryTree(staging.path, target.path);
        }
        return files;
      } finally {
        try {
          if (await staging.exists()) {
            await staging.delete(recursive: true);
          }
        } catch (_) {}
      }
    }

    await Directory(targetDir).create(recursive: true);
    return _writeArchiveEntries(
      archive: archive,
      destinationDir: targetDir,
      skipDotEntries: skipDotEntries,
    );
  }

  Future<int> _writeArchiveEntries({
    required Archive archive,
    required String destinationDir,
    required bool skipDotEntries,
  }) async {
    var files = 0;
    for (final entry in archive.files) {
      if (!entry.isFile) continue;
      final rel = entry.name.replaceAll('\\', '/');
      if (rel.contains('..')) continue;
      if (ZipPackageMeta.isReservedEntry(rel)) continue;
      if (skipDotEntries && _hasDotSegment(rel)) continue;
      final dest = File(p.joinAll([destinationDir, ...rel.split('/')]));
      await dest.parent.create(recursive: true);
      await dest.writeAsBytes(entry.content as List<int>, flush: true);
      files += 1;
    }
    return files;
  }

  Future<void> _copyDirectoryTree(String srcDir, String dstDir) async {
    final src = Directory(srcDir);
    await Directory(dstDir).create(recursive: true);
    await for (final entity in src.list(followLinks: false)) {
      final name = p.basename(entity.path);
      final destPath = p.join(dstDir, name);
      if (entity is Directory) {
        await _copyDirectoryTree(entity.path, destPath);
      } else if (entity is File) {
        await entity.copy(destPath);
      }
    }
  }

  bool _hasDotSegment(String relativePosixOrOs) {
    final parts = relativePosixOrOs.replaceAll('\\', '/').split('/');
    return parts.any((part) => part.startsWith('.'));
  }

  Future<Uint8List> packJsonEntry({
    required String entryName,
    required List<int> jsonUtf8,
  }) async {
    final archive = Archive()
      ..addFile(ArchiveFile(entryName, jsonUtf8.length, jsonUtf8));
    return Uint8List.fromList(ZipEncoder().encode(archive));
  }
}

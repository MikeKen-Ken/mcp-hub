import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';

import 'zip_directory_codec.dart';

/// 写入资源压缩包内的上传元数据（不进入解压后的 Skill/Command/Rule 目录）。
class ZipPackageMeta {
  const ZipPackageMeta({required this.uploadedAt});

  static const dirName = '__mcp_hub__';
  static const entryName = '$dirName/package.json';
  static const int maxMetaBytes = 64 * 1024;

  final DateTime uploadedAt;

  Map<String, dynamic> toJson() => {
        'uploadedAt': uploadedAt.toUtc().toIso8601String(),
      };

  factory ZipPackageMeta.fromJson(Map<String, dynamic> json) {
    final parsed = DateTime.tryParse(json['uploadedAt'] as String? ?? '');
    return ZipPackageMeta(
      uploadedAt: parsed ?? DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
    );
  }

  List<int> toUtf8Json() =>
      utf8.encode(const JsonEncoder.withIndent('  ').convert(toJson()));

  static bool isReservedEntry(String relativePath) {
    final name = relativePath.replaceAll('\\', '/');
    return name == entryName || name.startsWith('$dirName/');
  }

  static ZipPackageMeta? fromArchiveBytes(Uint8List bytes) {
    return fromInputStream(InputMemoryStream(bytes));
  }

  static ZipPackageMeta? fromInputStream(InputStream input) {
    final archive = decodeZipSafe(
      input,
      maxEntries: ZipDirectoryCodec.maxExtractEntries * 2,
      maxTotalBytes: ZipDirectoryCodec.maxExtractTotalBytes,
      rejectSymlinks: false,
    );
    for (final file in archive.files) {
      if (!file.isFile ||
          file.isSymbolicLink ||
          (file.mode & 0xf000) == 0xa000) {
        continue;
      }
      final segments = safeZipRelativeSegments(file.name);
      if (segments == null) continue;
      final name = segments.join('/');
      if (name != entryName && !name.endsWith('/$entryName')) continue;
      final metaBytes = readZipEntryBounded(file, maxMetaBytes);
      final decoded = jsonDecode(utf8.decode(metaBytes));
      if (decoded is Map<String, dynamic>) {
        return ZipPackageMeta.fromJson(decoded);
      }
      if (decoded is Map) {
        return ZipPackageMeta.fromJson(
          decoded.map((k, v) => MapEntry(k.toString(), v)),
        );
      }
    }
    return null;
  }
}

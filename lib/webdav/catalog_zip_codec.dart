import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:archive/archive.dart';

import '../common/resilient_file_ops.dart';
import 'catalog_sync_document.dart';
import 'webdav_zip_paths.dart';
import 'zip_directory_codec.dart';

/// MCP 清单 ↔ 固定名 `catalog.zip`（包内仅 `catalog.json`）。
class CatalogZipCodec {
  CatalogZipCodec({ZipDirectoryCodec? zipCodec})
    : _zipCodec = zipCodec ?? const ZipDirectoryCodec();

  final ZipDirectoryCodec _zipCodec;

  Future<Uint8List> encodeDocumentBytes(CatalogSyncDocument doc) {
    final jsonUtf8 = utf8.encode(
      const JsonEncoder.withIndent('  ').convert(doc.toJson()),
    );
    return _zipCodec.packJsonEntry(
      entryName: WebDavZipPaths.catalogEntryName,
      jsonUtf8: jsonUtf8,
    );
  }

  Future<void> writeDocument({
    required CatalogSyncDocument doc,
    required String zipPath,
  }) async {
    final bytes = await encodeDocumentBytes(doc);
    await ResilientFileOps.writeBytesAtomic(File(zipPath), bytes);
  }

  Future<CatalogSyncDocument> readDocument(String zipPath) async {
    final bytes = await File(zipPath).readAsBytes();
    return decodeBytesAsync(bytes);
  }

  static const int maxCatalogZipEntries = 64;
  static const int maxCatalogZipBytes = 8 * 1024 * 1024;

  Future<CatalogSyncDocument> decodeBytesAsync(Uint8List bytes) =>
      Isolate.run(() => _decodeCatalogZipBytes(bytes));

  CatalogSyncDocument decodeBytes(Uint8List bytes) =>
      _decodeCatalogZipBytes(bytes);
}

CatalogSyncDocument _decodeCatalogZipBytes(Uint8List bytes) {
  final archive = decodeZipSafe(
    InputMemoryStream(bytes),
    maxEntries: CatalogZipCodec.maxCatalogZipEntries,
    maxTotalBytes: CatalogZipCodec.maxCatalogZipBytes,
    rejectSymlinks: true,
  );
  ArchiveFile? entry;
  for (final file in archive.files) {
    if (file.isSymbolicLink || (file.mode & 0xf000) == 0xa000) {
      throw FormatException(
        'Archive contains unsupported symlink entry: ${file.name}',
      );
    }
    if (!file.isFile) continue;
    final segments = safeZipRelativeSegments(file.name);
    if (segments == null) {
      throw FormatException('Unsafe archive entry path: ${file.name}');
    }
    final name = segments.join('/');
    if (entry == null &&
        (name == WebDavZipPaths.catalogEntryName ||
            name.endsWith('/${WebDavZipPaths.catalogEntryName}'))) {
      entry = file;
    }
  }
  if (entry == null) {
    throw FormatException(
      'Archive is missing ${WebDavZipPaths.catalogEntryName}',
    );
  }
  final entryBytes = readZipEntryBounded(
    entry,
    CatalogZipCodec.maxCatalogZipBytes,
  );
  final decoded = jsonDecode(utf8.decode(entryBytes));
  if (decoded is Map<String, dynamic>) {
    return CatalogSyncDocument.fromJson(decoded);
  }
  if (decoded is Map) {
    return CatalogSyncDocument.fromJson(
      decoded.map((k, v) => MapEntry(k.toString(), v)),
    );
  }
  throw FormatException('catalog.json is not an object');
}

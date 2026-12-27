import 'dart:convert';
import 'dart:io';

import '../common/resilient_file_ops.dart';
import '../services/mcp_paths.dart';
import 'catalog_sync_document.dart';

/// Last successfully synced catalog baseline for three-way merge.
class CatalogSyncBaseStore {
  CatalogSyncBaseStore({String? Function()? pathProvider})
    : _pathProvider = pathProvider ?? (() => McpPaths.syncBasePath);

  final String? Function() _pathProvider;
  Future<void> _baseWriteChain = Future<void>.value();
  Future<void> _pendingWriteChain = Future<void>.value();

  String? get _pendingTombstonesPath {
    final basePath = _pathProvider();
    if (basePath == null) return null;
    return '$basePath.tombstones.json';
  }

  Future<CatalogSyncDocument> load() async {
    final path = _pathProvider();
    if (path == null) return CatalogSyncDocument.empty;
    final file = File(path);
    if (!await file.exists()) return CatalogSyncDocument.empty;
    try {
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is! Map<String, dynamic>) return CatalogSyncDocument.empty;
      return CatalogSyncDocument.fromJson(decoded);
    } catch (_) {
      return CatalogSyncDocument.empty;
    }
  }

  Future<void> save(CatalogSyncDocument doc) {
    final next = _baseWriteChain.then((_) => _writeBase(doc));
    _baseWriteChain = next.catchError((_) {});
    return next;
  }

  Future<void> _writeBase(CatalogSyncDocument doc) async {
    final path = _pathProvider();
    if (path == null) return;
    await ResilientFileOps.writeStringAtomic(
      File(path),
      const JsonEncoder.withIndent('  ').convert(doc.toJson()),
      keepBackup: true,
    );
  }

  Future<Map<String, int>> loadPendingTombstones() async {
    final path = _pendingTombstonesPath;
    if (path == null) return {};
    final file = File(path);
    if (!await file.exists()) return {};
    try {
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is! Map) return {};
      final result = <String, int>{};
      for (final entry in decoded.entries) {
        final key = entry.key.toString();
        final value = entry.value;
        if (value is int) {
          result[key] = value;
        }
      }
      return result;
    } catch (_) {
      return {};
    }
  }

  Future<void> savePendingTombstones(Map<String, int> tombstones) {
    final snapshot = Map<String, int>.from(tombstones);
    final next = _pendingWriteChain.then(
      (_) => _writePendingTombstones(snapshot),
    );
    _pendingWriteChain = next.catchError((_) {});
    return next;
  }

  Future<void> _writePendingTombstones(Map<String, int> tombstones) async {
    final path = _pendingTombstonesPath;
    if (path == null) return;
    final file = File(path);
    if (tombstones.isEmpty) {
      if (await file.exists()) {
        await ResilientFileOps.deleteEntityResilient(file);
      }
      return;
    }
    await ResilientFileOps.writeStringAtomic(file, jsonEncode(tombstones));
  }
}

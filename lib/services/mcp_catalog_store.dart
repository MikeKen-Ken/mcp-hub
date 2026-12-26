import 'dart:convert';
import 'dart:io';

import '../common/resilient_file_ops.dart';
import '../models/mcp_server_entry.dart';
import 'mcp_paths.dart';

/// Persist the local MCP catalog under `~/.mcp-hub/catalog.json`.
class McpCatalogStore {
  Future<List<McpServerEntry>> load() async {
    final path = McpPaths.catalogPath;
    if (path == null) return const [];
    final file = File(path);
    final primary = await _tryReadCatalogFile(file);
    if (primary != null) return primary;
    final backup = await _tryReadCatalogFile(File('${file.path}.bak'));
    return backup ?? const [];
  }

  Future<List<McpServerEntry>?> _tryReadCatalogFile(File file) async {
    try {
      if (!await file.exists()) return null;
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is! Map<String, dynamic>) return null;
      final list = decoded['servers'];
      if (list is! List) return null;
      return list
          .whereType<Map>()
          .map((e) => McpServerEntry.fromJson(Map<String, dynamic>.from(e)))
          .toList();
    } catch (_) {
      return null;
    }
  }

  Future<void> save(List<McpServerEntry> servers) async {
    final path = McpPaths.catalogPath;
    if (path == null) {
      throw StateError('catalog path unavailable');
    }
    final file = File(path);
    final payload = {
      'version': 1,
      'servers': servers.map((s) => s.toJson()).toList(),
    };
    await ResilientFileOps.writeStringAtomic(
      file,
      const JsonEncoder.withIndent('  ').convert(payload),
      keepBackup: true,
    );
  }
}

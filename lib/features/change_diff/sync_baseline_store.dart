import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:archive/archive_io.dart';

import '../../common/app_locale.dart';
import '../../models/mcp_server_entry.dart';
import '../../services/mcp_paths.dart';
import '../../webdav/zip_directory_codec.dart';
import '../config_backup/config_backup.dart';

/// Persists the last-synced baseline archive (`last_sync_baseline.zip`) so
/// uncommitted local changes can be diffed offline like `git status` / `git diff`.
class SyncBaselineStore {
  SyncBaselineStore({
    ConfigBackupService? backupService,
    String? Function()? baselineZipPathProvider,
  }) : _backupService = backupService ?? ConfigBackupService(),
       _baselineZipPathProvider =
           baselineZipPathProvider ?? (() => McpPaths.lastSyncBaselineZipPath);

  final ConfigBackupService _backupService;
  final String? Function() _baselineZipPathProvider;
  Future<void> _writeChain = Future<void>.value();

  String? get zipPath => _baselineZipPathProvider();

  Future<bool> exists() async {
    final path = zipPath;
    if (path == null) return false;
    return File(path).exists();
  }

  Future<DateTime?> lastCapturedAt() async {
    final path = zipPath;
    if (path == null) return null;
    final file = File(path);
    if (!await file.exists()) return null;
    try {
      final iso = await Isolate.run(() => _readBaselineExportedAtIsoSync(path));
      if (iso != null) {
        final parsed = DateTime.tryParse(iso);
        if (parsed != null) return parsed;
      }
    } catch (_) {}
    try {
      return (await file.lastModified()).toUtc();
    } catch (_) {
      return null;
    }
  }

  Future<ConfigBackupResult> capture({
    required List<McpServerEntry> servers,
  }) {
    final future = _writeChain.then((_) => _captureSerialized(servers));
    _writeChain = future.then((_) {}, onError: (_) {});
    return future;
  }

  Future<ConfigBackupResult> _captureSerialized(
    List<McpServerEntry> servers,
  ) async {
    final targetPath = zipPath;
    if (targetPath == null) {
      return ConfigBackupResult(
        ok: false,
        message: tr(
          '当前平台不支持同步基线快照',
          'Sync baseline snapshot is not supported on this platform',
        ),
      );
    }

    final targetFile = File(targetPath);
    await targetFile.parent.create(recursive: true);
    final stamp = DateTime.now().microsecondsSinceEpoch;
    final tmpPath = '$targetPath.$stamp.tmp';
    final bakPath = '$targetPath.$stamp.bak';
    final tmpFile = File(tmpPath);
    final bakFile = File(bakPath);
    var movedOriginalToBak = false;

    try {
      final result = await _backupService.exportToZip(
        zipPath: tmpPath,
        servers: servers,
        maskServerEnvSecrets: true,
      );
      if (!result.ok) {
        await _safeDelete(tmpFile);
        return result;
      }
      if (await targetFile.exists()) {
        await targetFile.rename(bakPath);
        movedOriginalToBak = true;
      }
      await tmpFile.rename(targetPath);
      await _safeDelete(bakFile);
      return ConfigBackupResult(
        ok: true,
        path: targetPath,
        fileCount: result.fileCount,
        serverCount: result.serverCount,
        message: tr(
          '已更新同步基线（${result.serverCount} 个 MCP，${result.fileCount} 个文件）',
          'Sync baseline captured (${result.serverCount} MCPs, ${result.fileCount} files)',
        ),
      );
    } catch (error) {
      await _safeDelete(tmpFile);
      if (movedOriginalToBak && !await targetFile.exists()) {
        try {
          if (await bakFile.exists()) {
            await bakFile.rename(targetPath);
          }
        } catch (_) {}
      }
      return ConfigBackupResult(
        ok: false,
        message: tr(
          '更新同步基线失败：$error',
          'Failed to capture sync baseline: $error',
        ),
      );
    }
  }

  Future<void> _safeDelete(File file) async {
    try {
      if (await file.exists()) {
        await file.delete();
      }
    } catch (_) {}
  }
}

String? _readBaselineExportedAtIsoSync(String zipPath) {
  final input = InputFileStream(zipPath);
  try {
    final archive = decodeZipSafe(input);
    for (final entry in archive.files) {
      if (!entry.isFile ||
          entry.isSymbolicLink ||
          (entry.mode & 0xf000) == 0xa000) {
        continue;
      }
      final normalized = entry.name.replaceAll('\\', '/');
      final parts = normalized.split('/');
      if (normalized == ConfigBackupManifest.fileName ||
          (parts.length == 2 && parts[1] == ConfigBackupManifest.fileName)) {
        final manifestBytes = readZipEntryBounded(entry, 1024 * 1024);
        final decoded = jsonDecode(utf8.decode(manifestBytes));
        if (decoded is Map<String, dynamic>) {
          return decoded['exportedAt'] as String?;
        }
      }
    }
    return null;
  } catch (_) {
    return null;
  } finally {
    input.closeSync();
  }
}

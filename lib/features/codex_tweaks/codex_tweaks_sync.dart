import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import '../../common/resilient_file_ops.dart';

import '../../webdav/webdav_config.dart';
import '../../webdav/webdav_zip_paths.dart';
import '../../webdav/webdav_zip_transfer.dart';
import '../../webdav/zip_directory_codec.dart';

/// An executable extension needs a narrower boundary than a generic folder sync.
/// Builds, Node grants, user profiles and credentials never enter this archive.
class CodexPackage {
  static const maxBytes = 4 * 1024 * 1024;
  final Map<String, Uint8List> _files;
  final String id;
  final String version;
  final String fingerprint;
  int get count => _files.length;

  CodexPackage._(this._files, this.id, this.version, this.fingerprint);

  static bool allowed(String name) =>
      name == 'package.json' ||
      name == 'README.md' ||
      RegExp(r'^src/[A-Za-z0-9_-]+\.(js|css)$').hasMatch(name);

  static CodexPackage _parse(Map<String, Uint8List> files, String expectedId) {
    if (!files.keys.toSet().containsAll({
          'package.json',
          'src/index.js',
          if (expectedId == 'ct-ken') 'src/node.js',
          'src/style.css',
        }) ||
        files.length > 100 ||
        files.values.fold<int>(0, (n, v) => n + v.length) > maxBytes) {
      throw const FormatException('Incomplete or oversized ct-ken package');
    }
    final manifest = jsonDecode(utf8.decode(files['package.json']!));
    if (manifest is! Map) {
      throw const FormatException('Unsupported ct-ken manifest');
    }
    final tweaks = manifest['codexTweaks'];
    final entry = tweaks is Map ? tweaks['entrypoints'] : null;
    final version = manifest['version'];
    final scripts = manifest['scripts'];
    final dependencies = manifest['dependencies'];
    if (!CodexTweaksSync.validId(expectedId) ||
        manifest['name'] != expectedId ||
        tweaks is! Map ||
        tweaks['apiVersion'] != 3 ||
        entry is! Map ||
        entry['renderer'] != 'src/index.js' ||
        entry.keys.any((k) => k != 'renderer' && k != 'node') ||
        (entry.containsKey('node')
            ? entry['node'] != 'src/node.js' ||
                  !files.containsKey('src/node.js')
            : expectedId == 'ct-ken' || files.containsKey('src/node.js')) ||
        version is! String ||
        !RegExp(r'^\d+\.\d+\.\d+([+-][\w.-]+)?$').hasMatch(version) ||
        (scripts is Map && scripts.isNotEmpty) ||
        (scripts is Iterable && scripts.isNotEmpty) ||
        (dependencies is Map && dependencies.isNotEmpty) ||
        (dependencies is Iterable && dependencies.isNotEmpty)) {
      throw const FormatException('Unsupported ct-ken manifest');
    }
    final names = files.keys.toList()..sort();
    final digest = sha256
        .convert(
          utf8.encode(
            jsonEncode({
              for (final name in names)
                name: sha256.convert(files[name]!).toString(),
            }),
          ),
        )
        .toString();
    return CodexPackage._(files, expectedId, version, digest);
  }

  static Future<CodexPackage?> read(
    Directory dir, {
    String expectedId = 'ct-ken',
  }) async {
    final kind = await FileSystemEntity.type(dir.path, followLinks: false);
    if (kind == FileSystemEntityType.notFound) return null;
    if (kind != FileSystemEntityType.directory) {
      throw const FormatException('Invalid directory');
    }
    final files = <String, Uint8List>{};
    var total = 0;
    for (final part in ['', 'src']) {
      final folder = part.isEmpty ? dir : Directory(p.join(dir.path, part));
      if (await FileSystemEntity.type(folder.path, followLinks: false) !=
          FileSystemEntityType.directory) {
        throw const FormatException('Missing source folder');
      }
      await for (final entity in folder.list(followLinks: false)) {
        final name = p.posix.join(part, p.basename(entity.path));
        if (!allowed(name)) continue;
        if (entity is! File ||
            files.length >= 100 ||
            (total += await entity.length()) > maxBytes) {
          throw const FormatException('Invalid source file');
        }
        files[name] = await entity.readAsBytes();
      }
    }
    return _parse(files, expectedId);
  }

  Uint8List zip() {
    final archive = Archive();
    for (final name in _files.keys.toList()..sort()) {
      final bytes = _files[name]!;
      archive.addFile(ArchiveFile(name, bytes.length, bytes));
    }
    return ZipEncoder().encodeBytes(archive);
  }

  static CodexPackage unpack(Uint8List bytes, {String expectedId = 'ct-ken'}) {
    if (bytes.length > maxBytes) throw const FormatException('ZIP too large');
    final archive = decodeZipSafe(
      InputMemoryStream(bytes),
      maxEntries: 100,
      maxTotalBytes: maxBytes,
      rejectSymlinks: true,
    );
    final files = <String, Uint8List>{};
    final seen = <String>{};
    var total = 0;
    for (final file in archive.files) {
      if (!file.isFile ||
          file.isSymbolicLink ||
          (file.mode & 0xf000) == 0xa000) {
        throw const FormatException('Unexpected ZIP entry');
      }
      final segments = safeZipRelativeSegments(file.name);
      if (segments == null) {
        throw const FormatException('Unexpected ZIP entry');
      }
      final name = segments.join('/');
      if (!allowed(name) ||
          !seen.add(name.toLowerCase()) ||
          files.length >= 100 ||
          file.size < 0 ||
          total + file.size > maxBytes) {
        throw const FormatException('Unexpected ZIP entry');
      }
      final remaining = maxBytes - total;
      final raw = readZipEntryBounded(file, remaining);
      if (raw.length != file.size) {
        throw const FormatException('Invalid ZIP length');
      }
      total += raw.length;
      if (total > maxBytes) {
        throw const FormatException('Unexpected ZIP entry');
      }
      files[name] = raw;
    }
    return _parse(files, expectedId);
  }
}

class CodexTweaksSync {
  CodexTweaksSync(this.root, {this.id = "ct-ken", WebDavZipTransfer? transfer})
    : _transfer = transfer ?? WebDavZipTransfer() {
    if (!validId(id)) throw ArgumentError.value(id);
  }
  final String id;
  static bool validId(String id) =>
      id.length <= 80 &&
      RegExp(r'^ct-ken(?:-[a-z0-9][a-z0-9_-]*)?$').hasMatch(id);
  Directory get packages => Directory(p.join(root.path, 'Tweaks', 'packages'));

  Future<List<CodexTweaksSync>> discover({WebDavConfig? remoteConfig}) async {
    final ids = <String>{'ct-ken'};
    if (remoteConfig == null) {
      if (await packages.exists()) {
        await for (final item in packages.list(followLinks: false)) {
          final name = p.basename(item.path);
          if (item is Directory && validId(name)) ids.add(name);
        }
      }
    } else {
      final client = _transfer.clientFor(remoteConfig);
      if (!remoteConfig.enabled || client == null) {
        throw StateError('WebDAV disabled');
      }
      final files = await _transfer.listRemoteDir(
        client: client,
        dir: WebDavZipPaths.remoteRoot(remoteConfig),
        forceRefresh: true,
      );
      const prefix = 'codex-tweaks-';
      for (final name in files.keys) {
        if (!name.startsWith(prefix) || !name.endsWith('.zip')) continue;
        final key = name.substring(prefix.length, name.length - 4);
        if (validId(key)) ids.add(key);
      }
    }
    return [
      for (final key in ids.toList()..sort())
        key == id ? this : CodexTweaksSync(root, id: key, transfer: _transfer),
    ];
  }

  final Directory root;
  final WebDavZipTransfer _transfer;

  static Directory? windowsRoot() {
    final path = Platform.environment['LOCALAPPDATA'];
    if (!Platform.isWindows || path == null || !p.isAbsolute(path)) return null;
    return Directory(p.join(path, 'Codex Tweaks'));
  }

  Directory get target => Directory(p.join(packages.path, id));
  Future<CodexPackage?> local() => CodexPackage.read(target, expectedId: id);
  String _path(WebDavConfig config) =>
      WebDavZipPaths.resourceZip(config, 'codex-tweaks-$id');

  Future<CodexPackage?> remote(WebDavConfig config) async {
    final client = _transfer.clientFor(config);
    if (!config.enabled || client == null) throw StateError('WebDAV disabled');
    final bytes = await _transfer.downloadBytes(
      client: client,
      remotePath: _path(config),
    );
    return bytes == null ? null : CodexPackage.unpack(bytes, expectedId: id);
  }

  Future<void> upload(
    WebDavConfig config,
    CodexPackage source,
    String? expectedRemote,
  ) async {
    if ((await remote(config))?.fingerprint != expectedRemote ||
        (await local())?.fingerprint != source.fingerprint) {
      throw const CodexSyncConflict();
    }
    await _transfer.uploadBytes(
      client: _transfer.clientFor(config)!,
      bytes: source.zip(),
      remotePath: _path(config),
    );
    if ((await remote(config))?.fingerprint != source.fingerprint) {
      throw const FormatException('Upload readback mismatch');
    }
  }

  /// Stage on the same volume, outside the watched packages directory.
  /// Keep a complete previous directory locally. Never grant execution here.
  Future<String?> apply(CodexPackage source, String? expectedLocal) async {
    final work = Directory(p.join(root.path, 'HubBackups'));
    await work.create(recursive: true);
    final ticket = await work.createTemp('$id-');
    final stage = Directory(p.join(ticket.path, 'incoming'));
    final backup = p.join(ticket.path, 'previous');
    var moved = false;
    try {
      await Directory(p.join(stage.path, 'src')).create(recursive: true);
      for (final e in source._files.entries) {
        await File(
          p.joinAll([stage.path, ...e.key.split('/')]),
        ).writeAsBytes(e.value, flush: true);
      }
      if ((await CodexPackage.read(stage, expectedId: id))?.fingerprint !=
          source.fingerprint) {
        throw const FormatException('Staging mismatch');
      }
      await target.parent.create(recursive: true);
      if ((await local())?.fingerprint != expectedLocal) {
        throw const CodexSyncConflict();
      }
      if (expectedLocal != null) {
        await target.rename(backup);
        moved = true;
      }
      try {
        await stage.rename(target.path);
      } catch (_) {
        if (moved && !await target.exists()) {
          await Directory(backup).rename(target.path);
        }
        rethrow;
      }
      if (moved) {
        final exactBackupName = RegExp('^${RegExp.escape(id)}-[^-]+\$');
        await ResilientFileOps.pruneOldBackupDirs(
          work,
          '$id-',
          3,
          preservePath: ticket.path,
          matcher: exactBackupName.hasMatch,
        );
      }
      return moved ? backup : null;
    } finally {
      if (await stage.exists()) await stage.delete(recursive: true);
      if (await ticket.list().isEmpty) await ticket.delete();
    }
  }
}

class CodexSyncConflict implements Exception {
  const CodexSyncConflict();
}

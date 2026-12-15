import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../../webdav/webdav_config.dart';
import '../../webdav/webdav_zip_paths.dart';
import '../../webdav/webdav_zip_transfer.dart';

/// An executable extension needs a narrower boundary than a generic folder sync.
/// Builds, Node grants, user profiles and credentials never enter this archive.
class CodexPackage {
  static const maxBytes = 4 * 1024 * 1024;
  final Map<String, Uint8List> _files;
  final String version;
  final String fingerprint;
  int get count => _files.length;

  CodexPackage._(this._files, this.version, this.fingerprint);

  static bool allowed(String name) =>
      name == 'package.json' ||
      name == 'README.md' ||
      RegExp(r'^src/[A-Za-z0-9_-]+\.(js|css)$').hasMatch(name);

  static CodexPackage _parse(Map<String, Uint8List> files) {
    if (!files.keys.toSet().containsAll({
          'package.json',
          'src/index.js',
          'src/node.js',
          'src/style.css',
        }) ||
        files.length > 100 ||
        files.values.fold<int>(0, (n, v) => n + v.length) > maxBytes) {
      throw const FormatException('Incomplete or oversized ct-ken package');
    }
    final manifest = jsonDecode(utf8.decode(files['package.json']!));
    final entry = manifest['codexTweaks']?['entrypoints'];
    final version = manifest['version'];
    if (manifest['name'] != 'ct-ken' ||
        manifest['codexTweaks']?['apiVersion'] != 3 ||
        entry?['renderer'] != 'src/index.js' ||
        entry?['node'] != 'src/node.js' ||
        version is! String ||
        !RegExp(r'^\d+\.\d+\.\d+([+-][\w.-]+)?$').hasMatch(version) ||
        (manifest['scripts'] ?? {}).isNotEmpty ||
        (manifest['dependencies'] ?? {}).isNotEmpty) {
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
    return CodexPackage._(files, version, digest);
  }

  static Future<CodexPackage?> read(Directory dir) async {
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
    return _parse(files);
  }

  Uint8List zip() {
    final archive = Archive();
    for (final name in _files.keys.toList()..sort()) {
      final bytes = _files[name]!;
      archive.addFile(ArchiveFile(name, bytes.length, bytes));
    }
    return ZipEncoder().encodeBytes(archive);
  }

  static CodexPackage unpack(Uint8List bytes) {
    if (bytes.length > maxBytes) throw const FormatException('ZIP too large');
    final archive = ZipDecoder().decodeBytes(bytes, verify: true);
    final files = <String, Uint8List>{};
    final seen = <String>{};
    var total = 0;
    for (final file in archive.files) {
      if (!file.isFile ||
          file.isSymbolicLink ||
          !allowed(file.name) ||
          !seen.add(file.name.toLowerCase()) ||
          files.length >= 100 ||
          file.size < 0 ||
          (total += file.size) > maxBytes) {
        throw const FormatException('Unexpected ZIP entry');
      }
      final raw = file.content;
      if (raw.length != file.size) {
        throw const FormatException('Invalid ZIP length');
      }
      files[file.name] = Uint8List.fromList(raw);
    }
    return _parse(files);
  }
}

class CodexTweaksSync {
  CodexTweaksSync(this.root, {WebDavZipTransfer? transfer})
    : _transfer = transfer ?? WebDavZipTransfer();
  final Directory root;
  final WebDavZipTransfer _transfer;

  static Directory? windowsRoot() {
    final path = Platform.environment['LOCALAPPDATA'];
    if (!Platform.isWindows || path == null || !p.isAbsolute(path)) return null;
    return Directory(p.join(path, 'Codex Tweaks'));
  }

  Directory get target =>
      Directory(p.join(root.path, 'Tweaks', 'packages', 'ct-ken'));
  Future<CodexPackage?> local() => CodexPackage.read(target);
  String _path(WebDavConfig config) =>
      WebDavZipPaths.resourceZip(config, 'codex-tweaks-ct-ken');

  Future<CodexPackage?> remote(WebDavConfig config) async {
    final client = _transfer.clientFor(config);
    if (!config.enabled || client == null) throw StateError('WebDAV disabled');
    final bytes = await _transfer.downloadBytes(
      client: client,
      remotePath: _path(config),
    );
    return bytes == null ? null : CodexPackage.unpack(bytes);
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
    final ticket = await work.createTemp('ct-ken-');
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
      if ((await CodexPackage.read(stage))?.fingerprint != source.fingerprint) {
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

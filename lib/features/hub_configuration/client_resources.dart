import 'dart:io';
import 'dart:isolate';

import 'package:archive/archive.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import '../../common/portable_json.dart';
import '../../common/resilient_file_ops.dart';
import '../../services/mcp_paths.dart';
import '../../common/sync_pack_filter.dart';
import '../../webdav/zip_directory_codec.dart';

/// A resource is either one known file or a specific resource directory.
/// Never walk a whole client home, especially OpenCode's config root.
class ClientResources {
  ClientResources(this.roots, this.backups, {this.skipCodex = false});
  final bool skipCodex;
  final Map<String, String> roots;
  final Directory backups;
  static const maxBytes = 128 * 1024 * 1024;
  static const int maxRetainedBackups = 3;
  static const singles = {'hooks.json', 'AGENTS.md'};
  static const kinds = {'skills', 'rules', 'commands', 'hooks', ...singles};
  static const retiredRoots = <String>{
    'workbuddy/skills',
    'workbuddy/rules',
    'workbuddy-ai/skills',
    'workbuddy-ai/rules',
    'deepseek/skills',
    'deepseek/AGENTS.md',
    'doubao/skills',
  };

  factory ClientResources.desktop({bool skipCodex = false}) => ClientResources(
    {
      'cursor/commands': McpPaths.cursorCommandsPath!,
      'cursor/skills': McpPaths.cursorSkillsPath!,
      'cursor/rules': McpPaths.cursorRulesPath!,
      'cursor/hooks': McpPaths.cursorHooksPath!,
      'cursor/hooks.json': McpPaths.cursorHooksJsonPath!,
      'codex/skills': McpPaths.codexSkillsPath!,
      'codex/rules': McpPaths.codexRulesPath!,
      'codex/AGENTS.md': McpPaths.codexAgentsMdPath!,
      'codex/hooks': McpPaths.codexHooksPath!,
      'codex/hooks.json': McpPaths.codexHooksJsonPath!,
      'opencode/skills': McpPaths.openCodeSkillsPath!,
      'opencode/commands': McpPaths.openCodeCommandsPath!,
      'opencode/AGENTS.md': McpPaths.openCodeRulesPath!,
    },
    Directory(p.join(McpPaths.hubDataRoot!, 'backups', 'portable')),
    skipCodex: skipCodex,
  );

  static bool allowed(String path) {
    final parts = path.split('/');
    if (parts.length < 2 ||
        !kinds.contains(parts[1]) ||
        singles.contains(parts[1]) != (parts.length == 2)) {
      return false;
    }
    if (parts.any(
      (s) =>
          s.isEmpty ||
          s == '.' ||
          s == '..' ||
          s.endsWith(' ') ||
          s.endsWith('.') ||
          s.startsWith('.') && s != '.syncignore' ||
          RegExp(r'[\\:\x00-\x1f<>|"?*]').hasMatch(s) ||
          RegExp(
            r'^(con|prn|aux|nul|com[1-9]|lpt[1-9])(\.|$)',
            caseSensitive: false,
          ).hasMatch(s),
    )) {
      return false;
    }
    if (SyncPackFilter.shouldSkipRelativePath(path)) return false;
    return !RegExp(
      r'^(mcp(_config)?\.json|config\.toml|opencode\.jsonc?|auth\.json|accounts\.json|credentials.*|secrets?\..*|.*\.(pem|pfx|key|sqlite|db))$',
      caseSensitive: false,
    ).hasMatch(parts.last);
  }

  Future<Map<String, Uint8List>> collect() async {
    final files = <String, Uint8List>{};
    var total = 0;
    Future<void> add(String name, String local) async {
      if (!allowed(name)) return;
      final file = File(local);
      if ((total += await file.length()) > maxBytes) {
        throw const FormatException('Client resources too large');
      }
      final bytes = await file.readAsBytes();
      files[name] = name.toLowerCase().endsWith('/hooks.json')
          ? PortableJson.hooks(bytes)
          : bytes;
    }

    for (final r in roots.entries) {
      if (skipCodex && r.key.startsWith('codex/')) continue;
      if (await FileSystemEntity.isLink(p.dirname(r.value))) continue;
      final type = await FileSystemEntity.type(r.value, followLinks: false);
      if (singles.contains(p.posix.basename(r.key))) {
        if (type == FileSystemEntityType.file) await add(r.key, r.value);
      } else if (type == FileSystemEntityType.directory) {
        final entries = await const ZipDirectoryCodec().collectDirectoryEntries(
          sourceDir: r.value,
          useSyncPackFilter: true,
        );
        for (final entry in entries) {
          await add('${r.key}/${entry.relativePath}', entry.filePath!);
        }
      }
    }
    return files;
  }

  String _key(String name) => name.split('/').take(2).join('/');
  Map<String, Uint8List> unpack(Uint8List bytes) =>
      _unpackClientResourcesData(bytes, roots.keys.toSet());

  Future<Map<String, Uint8List>> unpackAsync(Uint8List bytes) {
    final validRoots = roots.keys.toSet();
    return Isolate.run(() => _unpackClientResourcesData(bytes, validRoots));
  }

  // Preserve categories missing from a machine, including empty command folders.
  Uint8List pack(Map<String, Uint8List> local, Uint8List? previous) =>
      _packClientResourcesData(local, previous, roots.keys.toSet());

  Future<Uint8List> packAsync(
    Map<String, Uint8List> local,
    Uint8List? previous,
  ) {
    final validRoots = roots.keys.toSet();
    return Isolate.run(
      () => _packClientResourcesData(local, previous, validRoots),
    );
  }

  Future<int> restore(Uint8List bytes) async {
    final files = await unpackAsync(bytes);
    final writes = <String, File>{};
    for (final e in files.entries) {
      if (skipCodex && e.key.startsWith('codex/')) continue;
      final root = roots[_key(e.key)]!;
      final base = p.dirname(root);
      // Missing clients are left untouched.
      if (!await Directory(base).exists()) continue;
      final dest = p.joinAll([root, ...e.key.split('/').skip(2)]);
      await ResilientFileOps.assertNoSymlinkBetween(
        rootDir: base,
        targetPath: dest,
      );
      final file = File(dest);
      if (e.key.toLowerCase().endsWith('/hooks.json') && await file.exists()) {
        files[e.key] = PortableJson.hooks(e.value, await file.readAsBytes());
      }
      if (await file.exists() &&
          await file.length() == files[e.key]!.length &&
          listEquals(await file.readAsBytes(), files[e.key]!)) {
        continue;
      }
      writes[e.key] = file;
    }
    if (writes.isEmpty) return 0;
    await backups.create(recursive: true);
    final backup = await backups.createTemp('clients-');
    final done = <File, File?>{};
    try {
      for (final e in writes.entries) {
        final dst = e.value;
        File? old;
        if (await dst.exists()) {
          final path = p.joinAll([backup.path, ...e.key.split('/')]);
          await Directory(p.dirname(path)).create(recursive: true);
          old = await dst.copy(path);
        }
        await dst.parent.create(recursive: true);
        done[dst] = old;
        await dst.writeAsBytes(files[e.key]!, flush: true);
      }
    } catch (_) {
      for (final pair in done.entries.toList().reversed) {
        if (pair.value != null) {
          await pair.value!.copy(pair.key.path);
        } else if (await pair.key.exists()) {
          await pair.key.delete();
        }
      }
      rethrow;
    }
    await ResilientFileOps.pruneOldBackupDirs(
      backups,
      'clients-',
      maxRetainedBackups,
      preservePath: backup.path,
    );
    return writes.length;
  }
}

String _resourceGroupKey(String name) => name.split('/').take(2).join('/');

Map<String, Uint8List> _unpackClientResourcesData(
  Uint8List bytes,
  Set<String> validRoots,
) {
  if (bytes.length > ClientResources.maxBytes) {
    throw const FormatException('Package too large');
  }
  final input = InputMemoryStream(bytes);
  final archive = decodeZipSafe(
    input,
    maxEntries: 24000,
    maxTotalBytes: ClientResources.maxBytes,
    rejectSymlinks: true,
  );
  final files = <String, Uint8List>{};
  final seen = <String>{};
  var total = 0;
  for (final e in archive.files) {
    final groupKey = _resourceGroupKey(e.name);
    if (!e.isSymbolicLink &&
        e.isFile &&
        !validRoots.contains(groupKey) &&
        ClientResources.retiredRoots.contains(groupKey)) {
      continue;
    }
    if (e.isSymbolicLink ||
        (e.mode & 0xf000) == 0xa000 ||
        !e.isFile ||
        !ClientResources.allowed(e.name) ||
        !validRoots.contains(groupKey) ||
        !seen.add(e.name.toLowerCase()) ||
        e.size < 0 ||
        total + e.size > ClientResources.maxBytes ||
        seen.length > 24000) {
      throw const FormatException('Invalid resource entry');
    }
    final remaining = ClientResources.maxBytes - total;
    final data = readZipEntryBounded(e, remaining);
    total += data.length;
    if (data.length != e.size || total > ClientResources.maxBytes) {
      throw const FormatException('Invalid size');
    }
    files[e.name] = e.name.toLowerCase().endsWith('/hooks.json')
        ? PortableJson.hooks(data)
        : data;
  }
  return files;
}

Uint8List _packClientResourcesData(
  Map<String, Uint8List> local,
  Uint8List? previous,
  Set<String> validRoots,
) {
  final merged = previous == null
      ? <String, Uint8List>{}
      : _unpackClientResourcesData(previous, validRoots);
  final changed = local.keys.map(_resourceGroupKey).toSet();
  merged.removeWhere((name, _) => changed.contains(_resourceGroupKey(name)));
  merged.addAll(local);
  if (merged.values.fold<int>(0, (n, v) => n + v.length) >
      ClientResources.maxBytes) {
    throw const FormatException('Archive too large');
  }
  if (merged.length > 24000 ||
      merged.keys.map((s) => s.toLowerCase()).toSet().length !=
          merged.length) {
    throw const FormatException('Invalid resource count or duplicate path');
  }
  final archive = Archive();
  for (final name in merged.keys.toList()..sort()) {
    if (!ClientResources.allowed(name) ||
        !validRoots.contains(_resourceGroupKey(name))) {
      throw const FormatException('Unknown resource');
    }
    final data = name.toLowerCase().endsWith('/hooks.json')
        ? PortableJson.hooks(merged[name]!)
        : merged[name]!;
    archive.addFile(
      ArchiveFile(name, data.length, data)
        ..lastModTime = 0
        ..creationTime = 0,
    );
  }
  final packed = ZipEncoder().encodeBytes(archive);
  if (packed.length > ClientResources.maxBytes) {
    throw const FormatException('Archive too large');
  }
  return packed;
}

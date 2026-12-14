import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:archive/archive_io.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../../app_brand.dart';
import '../../common/app_locale.dart';
import '../../features/antigravity_plugins/antigravity_plugins.dart';
import '../../features/skill_sync/agent_resource_kind.dart';
import '../../features/skill_sync/cursor_hooks_bundle.dart';
import '../../features/skill_sync/skill_folder_copy.dart';
import '../../features/skill_sync/skill_target.dart';
import '../../models/mcp_server_entry.dart';
import '../../services/mcp_paths.dart';
import '../../webdav/zip_directory_codec.dart';
import 'config_backup_manifest.dart';
import 'config_backup_paths.dart';

/// 一次导出/导入的结果摘要。
class ConfigBackupResult {
  const ConfigBackupResult({
    required this.ok,
    required this.message,
    this.path,
    this.fileCount = 0,
    this.serverCount = 0,
  });

  final bool ok;
  final String message;
  final String? path;
  final int fileCount;
  final int serverCount;
}

/// 导入解析结果：资源已写盘；[servers] 需由 Hub 合并进 catalog。
class ConfigBackupImportPayload {
  const ConfigBackupImportPayload({required this.result, this.servers});

  final ConfigBackupResult result;
  final List<McpServerEntry>? servers;
}

/// 一项实际会写入备份包的 Agent 资源目录。
class ConfigBackupResourceSource {
  const ConfigBackupResourceSource({
    required this.sourcePath,
    required this.zipPath,
  });

  final String sourcePath;
  final String zipPath;
}

/// 把 MCP 清单与本机 Agent 配置打成 zip，或从 zip 恢复。
///
/// 不含 WebDAV 账号密码；含 catalog 中的 env/cwd 等本机字段（便于同机恢复）。
class ConfigBackupService {
  ConfigBackupService({
    SkillFolderCopy? folderCopy,
    Iterable<ConfigBackupResourceSource> Function()? resourceSourcesProvider,
    String? Function()? codexAgentsMdPathProvider,
    String? Function()? antigravityPluginsPathProvider,
    AntigravityConfigLayout? Function()? antigravityConfigLayoutProvider,
    CursorHooksBundle? hooksBundle,
    CursorHooksLayout? Function()? cursorHooksLayoutProvider,
  }) : _folderCopy = folderCopy ?? const SkillFolderCopy(),
       _resourceSourcesProvider =
           resourceSourcesProvider ?? _defaultResourceSources,
       _codexAgentsMdPathProvider =
           codexAgentsMdPathProvider ?? (() => McpPaths.codexAgentsMdPath),
       _antigravityPluginsPathProvider =
           antigravityPluginsPathProvider ??
           (() => McpPaths.antigravityPluginsPath),
       _antigravityConfigLayoutProvider =
           antigravityConfigLayoutProvider ??
           (antigravityPluginsPathProvider != null
               ? (() => null)
               : AntigravityConfigLayout.desktopDefault),
       _hooksBundle = hooksBundle ?? const CursorHooksBundle(),
       _cursorHooksLayoutProvider =
           cursorHooksLayoutProvider ?? CursorHooksLayout.antigravityUser;

  final SkillFolderCopy _folderCopy;
  final Iterable<ConfigBackupResourceSource> Function()
  _resourceSourcesProvider;
  final String? Function() _codexAgentsMdPathProvider;
  final String? Function() _antigravityPluginsPathProvider;
  final AntigravityConfigLayout? Function() _antigravityConfigLayoutProvider;
  final CursorHooksBundle _hooksBundle;
  final CursorHooksLayout? Function() _cursorHooksLayoutProvider;

  /// 建议的备份文件名（含时间戳）。
  String suggestedFileName([DateTime? at]) {
    final t = (at ?? DateTime.now()).toLocal();
    String two(int n) => n.toString().padLeft(2, '0');
    return 'AgentHub-backup-'
        '${t.year}${two(t.month)}${two(t.day)}-'
        '${two(t.hour)}${two(t.minute)}${two(t.second)}.zip';
  }

  /// 将当前配置导出到 [zipPath]。
  Future<ConfigBackupResult> exportToZip({
    required String zipPath,
    required List<McpServerEntry> servers,
    String? contentFingerprint,
  }) async {
    if (!McpPaths.isDesktopSupported) {
      return ConfigBackupResult(
        ok: false,
        message: tr(
          '当前平台不支持配置备份',
          'Configuration backup is not supported on this platform',
        ),
      );
    }

    final staging = await _createStagingDir('export');
    try {
      var fileCount = 0;

      final catalogPayload = {
        'version': 1,
        'servers': servers.map((s) => s.toJson()).toList(),
      };
      final catalogFile = File(
        p.join(staging.path, ConfigBackupPaths.catalogFile),
      );
      await catalogFile.writeAsString(
        const JsonEncoder.withIndent('  ').convert(catalogPayload),
      );
      fileCount += 1;

      // 与 WebDAV 约定一致：资源权威源为 Antigravity；其余客户端由转换生成（另存 Codex AGENTS.md）。
      for (final source in _resourceSourcesProvider()) {
        final type = FileSystemEntity.typeSync(
          source.sourcePath,
          followLinks: false,
        );
        if (type == FileSystemEntityType.notFound) continue;
        if (type == FileSystemEntityType.file) {
          final destDir = Directory(p.join(staging.path, source.zipPath));
          await destDir.create(recursive: true);
          await File(source.sourcePath).copy(
            p.join(destDir.path, p.basename(source.sourcePath)),
          );
          fileCount += 1;
          continue;
        }

        final copied = await _folderCopy.copyContents(
          sourceDir: source.sourcePath,
          targetDir: p.join(staging.path, source.zipPath),
        );
        fileCount += copied.copiedFiles;
      }

      fileCount += await _exportCursorHooks(
        p.join(
          staging.path,
          ConfigBackupPaths.resourceZipDir(
            AgentResourceKind.hook,
            SkillTarget.antigravity,
          ),
        ),
      );

      final agentsMd = _codexAgentsMdPathProvider();
      if (agentsMd != null) {
        final src = File(agentsMd);
        if (await src.exists()) {
          final dest = File(
            p.join(staging.path, ConfigBackupPaths.codexAgentsMdZipPath),
          );
          await dest.parent.create(recursive: true);
          await src.copy(dest.path);
          fileCount += 1;
        }
      }

      fileCount += await _exportAntigravityPlugins(
        p.join(staging.path, ConfigBackupPaths.antigravityPluginsZipDir),
      );

      final manifest = ConfigBackupManifest(
        formatVersion: ConfigBackupManifest.currentFormatVersion,
        exportedAt: DateTime.now().toUtc(),
        appName: AppBrand.displayName,
        fileCount: fileCount,
        contentFingerprint: contentFingerprint,
        notes:
            'Includes the MCP catalog, local Antigravity Skill/Rule/Hook resources, Antigravity plugins, and Codex AGENTS.md; '
            'excludes the WebDAV password and server repository clones.',
      );
      await File(
        p.join(staging.path, ConfigBackupManifest.fileName),
      ).writeAsString(
        const JsonEncoder.withIndent('  ').convert(manifest.toJson()),
      );

      final out = File(zipPath);
      await out.parent.create(recursive: true);
      if (await out.exists()) {
        await out.delete();
      }
      await _zipDirectoryFlat(staging, zipPath);

      return ConfigBackupResult(
        ok: true,
        path: zipPath,
        fileCount: fileCount,
        serverCount: servers.length,
        message: tr(
          '备份已导出：${servers.length} 个 MCP，$fileCount 个文件 → $zipPath',
          'Backup exported: ${servers.length} MCPs, $fileCount files → $zipPath',
        ),
      );
    } catch (error) {
      debugPrint('配置导出失败: $error');
      return ConfigBackupResult(
        ok: false,
        message: tr('导出失败：$error', 'Export failed: $error'),
      );
    } finally {
      await _safeDeleteDir(staging);
    }
  }

  /// 计算所有实际导出来源的内容指纹（在后台 Isolate 完成文件内容读取与 SHA-256），
  /// 不写入原文、密钥或本机绝对路径。
  ///
  /// 自动备份只在该指纹变化时创建 zip；手动导出不依赖此方法。
  Future<String> contentFingerprint({
    required List<McpServerEntry> servers,
  }) async {
    final entries = <ZipSourceEntry>[
      ZipSourceEntry(
        relativePath: ConfigBackupPaths.catalogFile,
        bytes: Uint8List.fromList(
          utf8.encode(
            const JsonEncoder.withIndent('  ').convert({
              'version': 1,
              'servers': servers.map((server) => server.toJson()).toList(),
            }),
          ),
        ),
      ),
    ];

    const codec = ZipDirectoryCodec();
    for (final source in _resourceSourcesProvider()) {
      final type = FileSystemEntity.typeSync(
        source.sourcePath,
        followLinks: false,
      );
      if (type == FileSystemEntityType.notFound) continue;
      if (type == FileSystemEntityType.file) {
        entries.add(
          ZipSourceEntry(
            relativePath: '${source.zipPath}/${p.basename(source.sourcePath)}',
            filePath: source.sourcePath,
          ),
        );
        continue;
      }
      final dirEntries = await codec.collectDirectoryEntries(
        sourceDir: source.sourcePath,
        skipDotEntries: true,
        useSyncPackFilter: true,
      );
      for (final entry in dirEntries) {
        entries.add(
          ZipSourceEntry(
            relativePath: '${source.zipPath}/${entry.relativePath}',
            filePath: entry.filePath,
            bytes: entry.bytes,
          ),
        );
      }
    }

    await _collectCursorHookEntries(entries, codec);
    await _collectAntigravityPluginEntries(entries, codec);

    final agentsMd = _codexAgentsMdPathProvider();
    if (agentsMd != null && await File(agentsMd).exists()) {
      entries.add(
        ZipSourceEntry(
          relativePath: ConfigBackupPaths.codexAgentsMdZipPath,
          filePath: agentsMd,
        ),
      );
    }

    return codec.computeEntriesHash(entries);
  }

  /// 从已有备份 zip 流式读取 `manifest.json` 中记录的内容指纹（未记录或无效包返回 `null`）。
  Future<String?> readManifestFingerprint(String zipPath) async {
    if (!await File(zipPath).exists()) return null;
    return Isolate.run(() => _readManifestFingerprintSync(zipPath));
  }

  static Iterable<ConfigBackupResourceSource> _defaultResourceSources() sync* {
    for (final resource in AgentResourceKind.values) {
      if (resource == AgentResourceKind.hook) continue;
      for (final target in resource.webDavTargets) {
        final path = ConfigBackupPaths.localDeployPath(resource, target);
        if (path == null) continue;
        yield ConfigBackupResourceSource(
          sourcePath: path,
          zipPath: ConfigBackupPaths.resourceZipDir(resource, target),
        );
      }
    }
  }

  /// 从备份 zip 恢复。返回解析出的 servers（由调用方写入 catalog）与资源恢复计数。
  Future<ConfigBackupImportPayload> importFromZip(String zipPath) async {
    if (!McpPaths.isDesktopSupported) {
      return ConfigBackupImportPayload(
        result: ConfigBackupResult(
          ok: false,
          message: tr(
            '当前平台不支持配置恢复',
            'Configuration backup is not supported on this platform',
          ),
        ),
      );
    }

    final zipFile = File(zipPath);
    if (!await zipFile.exists()) {
      return ConfigBackupImportPayload(
        result: ConfigBackupResult(
          ok: false,
          message: tr('未找到备份文件：$zipPath', 'Backup file not found: $zipPath'),
        ),
      );
    }

    final staging = await _createStagingDir('import');
    try {
      await extractFileToDisk(zipPath, staging.path);

      final root = await _resolveBackupRoot(staging);
      final manifestFile = File(
        p.join(root.path, ConfigBackupManifest.fileName),
      );
      if (!await manifestFile.exists()) {
        return ConfigBackupImportPayload(
          result: ConfigBackupResult(
            ok: false,
            message: tr(
              '无效的 Agent Hub 备份包（缺少 manifest.json）',
              'Invalid Agent Hub backup package (manifest.json is missing)',
            ),
          ),
        );
      }

      final manifestJson =
          jsonDecode(await manifestFile.readAsString()) as Map<String, dynamic>;
      final manifest = ConfigBackupManifest.fromJson(manifestJson);
      if (manifest.formatVersion > ConfigBackupManifest.currentFormatVersion) {
        return ConfigBackupImportPayload(
          result: ConfigBackupResult(
            ok: false,
            message: tr(
              '备份格式版本较新（v${manifest.formatVersion}），请先更新 ${AppBrand.displayName}',
              'Backup format is newer (v${manifest.formatVersion}); update ${AppBrand.displayName} first',
            ),
          ),
        );
      }

      List<McpServerEntry>? servers;
      final catalogFile = File(
        p.join(root.path, ConfigBackupPaths.catalogFile),
      );
      if (await catalogFile.exists()) {
        final decoded = jsonDecode(await catalogFile.readAsString());
        if (decoded is Map<String, dynamic>) {
          final list = decoded['servers'];
          if (list is List) {
            servers = list
                .whereType<Map>()
                .map(
                  (e) => McpServerEntry.fromJson(Map<String, dynamic>.from(e)),
                )
                .toList();
          }
        }
      }

      var restoredFiles = 0;
      for (final resource in AgentResourceKind.values) {
        if (resource == AgentResourceKind.hook) continue;
        for (final target in resource.webDavTargets) {
          final zipRel = ConfigBackupPaths.resourceZipDir(resource, target);
          final zipAbs = p.join(root.path, zipRel);
          if (!await Directory(zipAbs).exists()) continue;

          final deploy = ConfigBackupPaths.localDeployPath(resource, target);
          final cache = ConfigBackupPaths.localCachePath(resource, target);
          if (resource == AgentResourceKind.rule &&
              target == SkillTarget.antigravity &&
              deploy != null) {
            final srcGemini = File(p.join(zipAbs, 'GEMINI.md'));
            if (await srcGemini.exists()) {
              final dest = File(deploy);
              await dest.parent.create(recursive: true);
              await srcGemini.copy(dest.path);
              restoredFiles += 1;
            }
          } else if (deploy != null) {
            final copied = await _folderCopy.copyContents(
              sourceDir: zipAbs,
              targetDir: deploy,
            );
            restoredFiles += copied.copiedFiles;
          }
          if (cache != null) {
            await _folderCopy.copyContents(sourceDir: zipAbs, targetDir: cache);
          }
        }
      }

      restoredFiles += await _importCursorHooks(root);

      // 兼容旧备份中的 resources/*/{cursor,codex}。
      for (final legacyTarget in [SkillTarget.cursor, SkillTarget.codex]) {
        for (final resource in AgentResourceKind.values) {
          if (resource == AgentResourceKind.hook) continue;
          final zipRel = ConfigBackupPaths.resourceZipDir(
            resource,
            legacyTarget,
          );
          final zipAbs = p.join(root.path, zipRel);
          if (!await Directory(zipAbs).exists()) continue;
          final deploy = ConfigBackupPaths.localDeployPath(
            resource,
            legacyTarget,
          );
          if (deploy == null) continue;
          final copied = await _folderCopy.copyContents(
            sourceDir: zipAbs,
            targetDir: deploy,
          );
          restoredFiles += copied.copiedFiles;
        }
      }

      final agentsZip = File(
        p.join(root.path, ConfigBackupPaths.codexAgentsMdZipPath),
      );
      final agentsLocal = McpPaths.codexAgentsMdPath;
      if (await agentsZip.exists() && agentsLocal != null) {
        final dest = File(agentsLocal);
        await dest.parent.create(recursive: true);
        await agentsZip.copy(dest.path);
        restoredFiles += 1;
      }

      restoredFiles += await _importAntigravityPlugins(root);

      final serverCount = servers?.length ?? 0;
      return ConfigBackupImportPayload(
        servers: servers,
        result: ConfigBackupResult(
          ok: true,
          path: zipPath,
          fileCount: restoredFiles,
          serverCount: serverCount,
          message: servers == null
              ? tr(
                  '已恢复 Agent 配置：$restoredFiles 个文件（备份中未包含 MCP 清单）',
                  'Agent configuration restored: $restoredFiles files (backup contained no MCP catalog)',
                )
              : tr(
                  '备份已恢复：$serverCount 个 MCP，$restoredFiles 个文件',
                  'Backup restored: $serverCount MCPs, $restoredFiles files',
                ),
        ),
      );
    } catch (error) {
      debugPrint('配置导入失败: $error');
      return ConfigBackupImportPayload(
        result: ConfigBackupResult(
          ok: false,
          message: tr('导入失败：$error', 'Import failed: $error'),
        ),
      );
    } finally {
      await _safeDeleteDir(staging);
    }
  }

  Future<int> _exportCursorHooks(String zipAbs) async {
    final layout = _cursorHooksLayoutProvider();
    if (layout == null) return 0;
    final copied = await _hooksBundle.exportFromLayout(
      layout: layout,
      bundleDir: zipAbs,
    );
    return copied.copiedFiles;
  }

  Future<int> _importCursorHooks(Directory root) async {
    final agyRel = ConfigBackupPaths.resourceZipDir(
      AgentResourceKind.hook,
      SkillTarget.antigravity,
    );
    final legacyCursorRel = ConfigBackupPaths.resourceZipDir(
      AgentResourceKind.hook,
      SkillTarget.cursor,
    );
    final agyAbs = p.join(root.path, agyRel);
    final cursorAbs = p.join(root.path, legacyCursorRel);
    final zipAbs = await Directory(agyAbs).exists()
        ? agyAbs
        : (await Directory(cursorAbs).exists() ? cursorAbs : '');
    if (zipAbs.isEmpty) return 0;
    final layout = _cursorHooksLayoutProvider();
    var count = 0;
    if (layout != null) {
      final applied = await _hooksBundle.applyToLayout(
        bundleDir: zipAbs,
        layout: layout,
      );
      count += applied.copiedFiles;
    }
    final cache = ConfigBackupPaths.localCachePath(
      AgentResourceKind.hook,
      SkillTarget.antigravity,
    );
    if (cache != null) {
      await _folderCopy.copyContents(sourceDir: zipAbs, targetDir: cache);
    }
    return count;
  }

  Future<void> _collectCursorHookEntries(
    List<ZipSourceEntry> out,
    ZipDirectoryCodec codec,
  ) async {
    final layout = _cursorHooksLayoutProvider();
    if (layout == null) return;
    final zipPrefix = ConfigBackupPaths.resourceZipDir(
      AgentResourceKind.hook,
      SkillTarget.antigravity,
    );
    final jsonFile = File(layout.hooksJsonPath);
    if (await jsonFile.exists()) {
      out.add(
        ZipSourceEntry(
          relativePath: '$zipPrefix/${CursorHooksBundle.jsonFileName}',
          filePath: jsonFile.path,
        ),
      );
    }
    final hooksDir = Directory(layout.hooksDirectoryPath);
    if (!await hooksDir.exists()) return;
    final entries = await codec.collectDirectoryEntries(
      sourceDir: hooksDir.path,
      skipDotEntries: true,
      useSyncPackFilter: true,
    );
    for (final entry in entries) {
      out.add(
        ZipSourceEntry(
          relativePath:
              '$zipPrefix/${CursorHooksBundle.scriptsDirName}/${entry.relativePath}',
          filePath: entry.filePath,
          bytes: entry.bytes,
        ),
      );
    }
  }

  Future<int> _exportAntigravityPlugins(String zipAbs) async {
    var files = 0;
    final pluginsRoot = _antigravityPluginsPathProvider();
    if (pluginsRoot != null) {
      final discovered = await AntigravityPluginInfo.scanDirectory(pluginsRoot);
      for (final plugin in discovered) {
        if (plugin.isExternalOrMarketplace) continue;
        files += await AntigravityPluginPackFilter.copyFilteredDirectory(
          sourceDir: plugin.path,
          targetDir: p.join(zipAbs, plugin.dirName),
        );
      }
    }
    final configLayout = _antigravityConfigLayoutProvider();
    if (configLayout != null &&
        await AntigravityConfigSync.hasLocalConfig(configLayout)) {
      files += await AntigravityConfigSync.collectToBundleDir(
        layout: configLayout,
        targetConfigBundleDir: p.join(
          zipAbs,
          AntigravityConfigSync.bundleDirName,
        ),
      );
    }
    return files;
  }

  Future<int> _importAntigravityPlugins(Directory root) async {
    final zipAbs = p.join(root.path, ConfigBackupPaths.antigravityPluginsZipDir);
    if (!await Directory(zipAbs).exists()) return 0;
    var files = 0;
    final pluginsRoot = _antigravityPluginsPathProvider();
    if (pluginsRoot != null) {
      final restoredList = await AntigravityPluginInfo.scanDirectory(zipAbs);
      for (final plugin in restoredList) {
        files += await AntigravityPluginPackFilter.copyFilteredDirectory(
          sourceDir: plugin.path,
          targetDir: p.join(pluginsRoot, plugin.dirName),
        );
      }
    }
    final configLayout = _antigravityConfigLayoutProvider();
    final configBundleDir = p.join(
      zipAbs,
      AntigravityConfigSync.bundleDirName,
    );
    if (configLayout != null && await Directory(configBundleDir).exists()) {
      files += await AntigravityConfigSync.mergeIntoLocal(
        sourceConfigBundleDir: configBundleDir,
        layout: configLayout,
      );
    }
    return files;
  }

  Future<void> _collectAntigravityPluginEntries(
    List<ZipSourceEntry> out,
    ZipDirectoryCodec codec,
  ) async {
    final pluginsRoot = _antigravityPluginsPathProvider();
    if (pluginsRoot != null) {
      final discovered = await AntigravityPluginInfo.scanDirectory(pluginsRoot);
      for (final plugin in discovered) {
        if (plugin.isExternalOrMarketplace) continue;
        final entries = await codec.collectDirectoryEntries(
          sourceDir: plugin.path,
          skipDotEntries: false,
          useSyncPackFilter: true,
        );
        for (final entry in entries) {
          out.add(
            ZipSourceEntry(
              relativePath:
                  '${ConfigBackupPaths.antigravityPluginsZipDir}/${plugin.dirName}/${entry.relativePath}',
              filePath: entry.filePath,
              bytes: entry.bytes,
            ),
          );
        }
      }
    }
    final configLayout = _antigravityConfigLayoutProvider();
    if (configLayout != null &&
        await AntigravityConfigSync.hasLocalConfig(configLayout)) {
      final configEntries = await AntigravityConfigSync.collectBundleEntries(
        layout: configLayout,
        bundlePrefix:
            '${ConfigBackupPaths.antigravityPluginsZipDir}/${AntigravityConfigSync.bundleDirName}',
      );
      out.addAll(configEntries);
    }
  }

  /// 将目录内容打成 zip（条目路径相对 [dir]，不含外层目录名）。
  Future<void> _zipDirectoryFlat(Directory dir, String zipPath) async {
    final archive = Archive();
    await for (final entity in dir.list(recursive: true, followLinks: false)) {
      if (entity is! File) continue;
      final rel = p.posix.joinAll(
        p.split(p.relative(entity.path, from: dir.path)),
      );
      final data = await entity.readAsBytes();
      archive.addFile(ArchiveFile(rel, data.length, data));
    }
    final encoded = ZipEncoder().encode(archive);
    await File(zipPath).writeAsBytes(encoded, flush: true);
  }

  /// 兼容「多包一层目录」的备份 zip。
  Future<Directory> _resolveBackupRoot(Directory extracted) async {
    final direct = File(p.join(extracted.path, ConfigBackupManifest.fileName));
    if (await direct.exists()) return extracted;

    await for (final entity in extracted.list(followLinks: false)) {
      if (entity is! Directory) continue;
      final nested = File(p.join(entity.path, ConfigBackupManifest.fileName));
      if (await nested.exists()) return entity;
    }
    return extracted;
  }

  Future<Directory> _createStagingDir(String kind) async {
    final dir = Directory(
      p.join(
        Directory.systemTemp.path,
        'mcp_hub_backup_${kind}_${DateTime.now().microsecondsSinceEpoch}',
      ),
    );
    if (await dir.exists()) {
      await dir.delete(recursive: true);
    }
    await dir.create(recursive: true);
    return dir;
  }

  Future<void> _safeDeleteDir(Directory dir) async {
    try {
      if (await dir.exists()) {
        await dir.delete(recursive: true);
      }
    } catch (error) {
      debugPrint('清理备份临时目录失败: $error');
    }
  }
}

String? _readManifestFingerprintSync(String zipPath) {
  final input = InputFileStream(zipPath);
  try {
    final archive = ZipDecoder().decodeStream(input);
    ArchiveFile? manifestEntry;
    for (final entry in archive.files) {
      if (!entry.isFile) continue;
      final normalized = entry.name.replaceAll('\\', '/');
      if (normalized == ConfigBackupManifest.fileName) {
        manifestEntry = entry;
        break;
      }
      if (manifestEntry == null) {
        final parts = normalized.split('/');
        if (parts.length == 2 && parts[1] == ConfigBackupManifest.fileName) {
          manifestEntry = entry;
        }
      }
    }
    if (manifestEntry == null) return null;
    final bytes = manifestEntry.content as List<int>;
    final decoded = jsonDecode(utf8.decode(bytes));
    if (decoded is! Map<String, dynamic>) return null;
    return ConfigBackupManifest.fromJson(decoded).contentFingerprint;
  } catch (_) {
    return null;
  } finally {
    input.closeSync();
  }
}

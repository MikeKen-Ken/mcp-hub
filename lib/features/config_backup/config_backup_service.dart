import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:archive/archive_io.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../../app_brand.dart';
import '../../common/app_locale.dart';
import '../../common/resilient_file_ops.dart';
import '../../common/writable_temp.dart';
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

  /// Deterministically hashes an MCP environment variable value so baselines
  /// and diffs never store plaintext secrets while remaining symmetrically
  /// comparable.
  static String maskEnvValueDeterministic(String key, String value) {
    final digest = sha256.convert(utf8.encode('$key=$value')).toString();
    return 'sha256:$digest';
  }

  /// Returns a copy of [server] with all `env` map values deterministically
  /// masked while preserving every key name.
  static McpServerEntry maskServerEntryEnv(McpServerEntry server) {
    if (server.env.isEmpty) return server;
    return server.copyWith(
      env: {
        for (final entry in server.env.entries)
          entry.key: maskEnvValueDeterministic(entry.key, entry.value),
      },
    );
  }

  /// Serializes `catalog.json` bytes with optional deterministic `env` masking.
  static Uint8List serializeCatalogJsonBytes(
    List<McpServerEntry> servers, {
    bool maskServerEnvSecrets = false,
  }) {
    final encoded = const JsonEncoder.withIndent('  ').convert({
      'version': 1,
      'servers': [
        for (final server in servers)
          (maskServerEnvSecrets ? maskServerEntryEnv(server) : server).toJson(),
      ],
    });
    return Uint8List.fromList(utf8.encode(encoded));
  }

  /// 将当前配置导出到 [zipPath]。
  Future<ConfigBackupResult> exportToZip({
    required String zipPath,
    required List<McpServerEntry> servers,
    String? contentFingerprint,
    List<ZipSourceEntry>? precollectedEntries,
    bool maskServerEnvSecrets = false,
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

    try {
      final entries =
          precollectedEntries ??
          await _collectBackupEntries(
            servers: servers,
            maskServerEnvSecrets: maskServerEnvSecrets,
          );
      final manifest = ConfigBackupManifest(
        formatVersion: ConfigBackupManifest.currentFormatVersion,
        exportedAt: DateTime.now().toUtc(),
        appName: AppBrand.displayName,
        fileCount: entries.length,
        contentFingerprint: contentFingerprint,
        notes:
            'Includes the MCP catalog, local Antigravity Skill/Rule/Hook resources, Antigravity plugins, and Codex AGENTS.md; '
            'excludes the WebDAV password and server repository clones.',
      );
      final manifestBytes = utf8.encode(
        const JsonEncoder.withIndent('  ').convert(manifest.toJson()),
      );
      const codec = ZipDirectoryCodec();
      final packed = await codec.packEntriesToBytes(
        entries: entries,
        extraEntries: {ConfigBackupManifest.fileName: manifestBytes},
      );
      await ResilientFileOps.writeBytesAtomic(File(zipPath), packed.bytes);

      return ConfigBackupResult(
        ok: true,
        path: zipPath,
        fileCount: entries.length,
        serverCount: servers.length,
        message: tr(
          '备份已导出：${servers.length} 个 MCP，${entries.length} 个文件 → $zipPath',
          'Backup exported: ${servers.length} MCPs, ${entries.length} files → $zipPath',
        ),
      );
    } catch (error) {
      debugPrint('配置导出失败: $error');
      return ConfigBackupResult(
        ok: false,
        message: tr('导出失败：$error', 'Export failed: $error'),
      );
    }
  }

  /// 一次采集导出条目并计算 SHA-256 指纹，供自动备份复用条目避免重复扫盘。
  Future<({List<ZipSourceEntry> entries, String fingerprint})>
  collectEntriesAndFingerprint({
    required List<McpServerEntry> servers,
    bool maskServerEnvSecrets = false,
  }) async {
    final entries = await _collectBackupEntries(
      servers: servers,
      maskServerEnvSecrets: maskServerEnvSecrets,
    );
    final fingerprint = await const ZipDirectoryCodec().computeEntriesHash(
      entries,
    );
    return (entries: entries, fingerprint: fingerprint);
  }

  /// 计算所有实际导出来源的内容指纹（在后台 Isolate 完成文件内容读取与 SHA-256），
  /// 不写入原文、密钥或本机绝对路径。
  ///
  /// 自动备份只在该指纹变化时创建 zip；手动导出不依赖此方法。
  Future<String> contentFingerprint({
    required List<McpServerEntry> servers,
    bool maskServerEnvSecrets = false,
  }) async =>
      (await collectEntriesAndFingerprint(
        servers: servers,
        maskServerEnvSecrets: maskServerEnvSecrets,
      )).fingerprint;

  Future<List<ZipSourceEntry>> _collectBackupEntries({
    required List<McpServerEntry> servers,
    bool maskServerEnvSecrets = false,
  }) async {
    final entries = <ZipSourceEntry>[
      ZipSourceEntry(
        relativePath: ConfigBackupPaths.catalogFile,
        bytes: serializeCatalogJsonBytes(
          servers,
          maskServerEnvSecrets: maskServerEnvSecrets,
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

    return entries;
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
      await const ZipDirectoryCodec().extractTo(
        zipPath: zipPath,
        targetDir: staging.path,
        wipeTarget: false,
        skipDotEntries: false,
      );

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
              await ResilientFileOps.copyFileIfChanged(srcGemini, dest);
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
          if (resource == AgentResourceKind.rule &&
              legacyTarget == SkillTarget.codex) {
            final srcAgents = File(p.join(zipAbs, 'AGENTS.md'));
            final agentsLocal =
                _codexAgentsMdPathProvider() ??
                ConfigBackupPaths.localDeployPath(resource, legacyTarget);
            if (await srcAgents.exists() && agentsLocal != null) {
              await ResilientFileOps.copyFileIfChanged(
                srcAgents,
                File(agentsLocal),
              );
              restoredFiles += 1;
            }
            continue;
          }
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
      final agentsLocal = _codexAgentsMdPathProvider();
      if (await agentsZip.exists() && agentsLocal != null) {
        final dest = File(agentsLocal);
        await ResilientFileOps.copyFileIfChanged(agentsZip, dest);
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
                  '已恢复文件夹资源：$restoredFiles 个文件（备份中未包含 MCP 清单）',
                  'Folder resources restored: $restoredFiles files (backup contained no MCP catalog)',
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

  Future<Directory> _createStagingDir(String kind) =>
      WritableTemp.createDir('mcp_hub_backup_$kind');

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
    final archive = decodeZipSafe(input);
    ArchiveFile? manifestEntry;
    for (final entry in archive.files) {
      if (!entry.isFile ||
          entry.isSymbolicLink ||
          (entry.mode & 0xf000) == 0xa000) {
        continue;
      }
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
    final bytes = readZipEntryBounded(manifestEntry, 1024 * 1024);
    final decoded = jsonDecode(utf8.decode(bytes));
    if (decoded is! Map<String, dynamic>) return null;
    return ConfigBackupManifest.fromJson(decoded).contentFingerprint;
  } catch (_) {
    return null;
  } finally {
    input.closeSync();
  }
}

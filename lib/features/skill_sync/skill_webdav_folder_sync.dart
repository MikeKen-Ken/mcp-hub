import '../../common/portable_json.dart';
import 'dart:io' as io;
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:webdav_client/webdav_client.dart';

import '../../common/resilient_file_ops.dart';
import '../../common/sync_pack_filter.dart';
import '../../common/sync_progress.dart';
import '../../common/writable_temp.dart';
import '../../webdav/upload_size_warnings.dart';
import '../../webdav/package_sync_state_store.dart';
import '../../webdav/webdav_config.dart';
import '../../webdav/webdav_zip_paths.dart';
import '../../webdav/webdav_zip_transfer.dart';
import '../../webdav/zip_directory_codec.dart';
import '../../webdav/zip_package_meta.dart';
import 'skill_folder_copy.dart';

/// 一次文件夹压缩包传输的结果。
class SkillFolderTransferResult {
  const SkillFolderTransferResult({
    required this.fileCount,
    this.uploadedAt,
    this.skipped = false,
    this.dirHash,
  });

  final int fileCount;
  final DateTime? uploadedAt;
  final bool skipped;
  final String? dirHash;
}

class SkillFolderPushResult {
  const SkillFolderPushResult({required this.fileCount, this.skipped = false});

  final int fileCount;
  final bool skipped;
}

/// WebDAV 与本地 Skill 文件夹之间的压缩包下载/上传/合并。
class SkillWebDavFolderSync {
  SkillWebDavFolderSync({
    WebDavZipTransfer? zipTransfer,
    ZipDirectoryCodec? zipCodec,
    SkillFolderCopy? folderCopy,
    PackageSyncStateStore? syncStateStore,
  }) : _zipTransfer = zipTransfer ?? WebDavZipTransfer(),
       _zipCodec = zipCodec ?? const ZipDirectoryCodec(),
       _folderCopy = folderCopy ?? const SkillFolderCopy(),
       _syncStateStore = syncStateStore ?? PackageSyncStateStore();

  final WebDavZipTransfer _zipTransfer;
  final ZipDirectoryCodec _zipCodec;
  final SkillFolderCopy _folderCopy;
  final PackageSyncStateStore _syncStateStore;
  final Map<String, bool> _lastPushSkippedByResource = {};

  bool consumePushSkipped(String resourceWireName) {
    return _lastPushSkippedByResource.remove(resourceWireName) ?? false;
  }

  Client? clientFor(WebDavConfig config) => _zipTransfer.clientFor(config);

  /// `{remotePath}/skills/cursor`（旧目录树，仅下载回退）。
  String remoteSkillsDir(WebDavConfig config, String targetWireName) {
    return remoteResourceDir(config, 'skills', targetWireName);
  }

  /// `{remotePath}/{skills|commands|rules}/cursor`
  String remoteResourceDir(
    WebDavConfig config,
    String resourceWireName,
    String targetWireName,
  ) {
    return '${WebDavZipPaths.remoteRoot(config)}/$resourceWireName/$targetWireName';
  }

  String remoteResourceZip(WebDavConfig config, String resourceWireName) {
    return WebDavZipPaths.resourceZip(config, resourceWireName);
  }

  Future<DateTime?> peekRemoteUploadedAt({
    required Client client,
    required WebDavConfig config,
    required String resourceWireName,
  }) {
    return _zipTransfer.readRemoteModifiedAt(
      client: client,
      remotePath: remoteResourceZip(config, resourceWireName),
    );
  }

  /// 将远端压缩包镜像到本地（先清空本地目录再解压）。
  Future<SkillFolderTransferResult> pullFolder({
    required Client client,
    required WebDavConfig config,
    required String resourceWireName,
    required String targetWireName,
    required String localDir,
    bool force = false,
    void Function(int done, int total)? onProgress,
    SyncCancellationToken? cancellationToken,
  }) async {
    cancellationToken?.throwIfCancelled();
    onProgress?.call(0, 1);
    final zipRemote = remoteResourceZip(config, resourceWireName);
    final scope = PackageSyncStateStore.scopeFor(config);
    final remoteStat = await _safeReadRemoteStat(client, zipRemote);
    cancellationToken?.throwIfCancelled();
    final saved = _syncStateStore.get(resourceWireName);

    if (!force &&
        remoteStat?.fingerprint != null &&
        saved != null &&
        saved.configScope == scope &&
        saved.cacheMatchesRemote &&
        saved.remoteFingerprint == remoteStat!.fingerprint &&
        saved.localCacheHash != null &&
        await io.Directory(localDir).exists()) {
      final cachedEntries = await _zipCodec.collectDirectoryEntries(
        sourceDir: localDir,
        useSyncPackFilter: true,
      );
      final currentCacheHash = await _zipCodec.computeEntriesHash(
        cachedEntries,
      );
      if (currentCacheHash == saved.localCacheHash) {
        onProgress?.call(1, 1);
        return SkillFolderTransferResult(
          fileCount: cachedEntries.length,
          uploadedAt: remoteStat.modifiedAt,
          skipped: true,
        );
      }
    }

    final extracted = await _downloadZipToDir(
      client: client,
      remoteZip: zipRemote,
      remoteStat: remoteStat,
      localDir: localDir,
      wipeTarget: true,
      cancellationToken: cancellationToken,
    );
    if (extracted != null) {
      final newCacheHash =
          extracted.dirHash ??
          await _zipCodec.computeEntriesHash(
            await _zipCodec.collectDirectoryEntries(
              sourceDir: localDir,
              useSyncPackFilter: true,
            ),
          );
      await _syncStateStore.save(
        resourceWireName,
        PackageSyncState(
          configScope: scope,
          lastUploadedHash: saved?.configScope == scope
              ? saved?.lastUploadedHash
              : null,
          remoteFingerprint: remoteStat?.fingerprint,
          localCacheHash: newCacheHash,
          cacheMatchesRemote: true,
        ),
      );
      onProgress?.call(1, 1);
      return extracted;
    }

    debugPrint('未找到 $zipRemote，回退旧目录树下载');
    final files = await _pullLegacyTree(
      client: client,
      remoteDir: remoteResourceDir(config, resourceWireName, targetWireName),
      localDir: localDir,
      onProgress: onProgress,
      cancellationToken: cancellationToken,
    );
    return SkillFolderTransferResult(fileCount: files);
  }

  /// 下载压缩包后合并复制到本地（覆盖同名，不删除本地多余项）。
  Future<SkillFolderTransferResult> mergeFolder({
    required Client client,
    required WebDavConfig config,
    required String resourceWireName,
    required String targetWireName,
    required String localDir,
    bool force = false,
    bool allowSkipIfRemoteUnchanged = true,
    void Function(int done, int total)? onProgress,
    SyncCancellationToken? cancellationToken,
  }) async {
    cancellationToken?.throwIfCancelled();
    onProgress?.call(0, 1);
    final zipRemote = remoteResourceZip(config, resourceWireName);
    final scope = PackageSyncStateStore.scopeFor(config);
    final remoteStat = await _safeReadRemoteStat(client, zipRemote);
    cancellationToken?.throwIfCancelled();
    final saved = _syncStateStore.get(resourceWireName);

    if (!force &&
        allowSkipIfRemoteUnchanged &&
        remoteStat?.fingerprint != null &&
        saved != null &&
        saved.configScope == scope &&
        saved.remoteFingerprint == remoteStat!.fingerprint &&
        await io.Directory(localDir).exists()) {
      final localEntries = await _zipCodec.collectDirectoryEntries(
        sourceDir: localDir,
        useSyncPackFilter: true,
      );
      onProgress?.call(1, 1);
      return SkillFolderTransferResult(
        fileCount: localEntries.length,
        uploadedAt: remoteStat.modifiedAt,
        skipped: true,
      );
    }

    final extracted = await _downloadZipToDir(
      client: client,
      remoteZip: zipRemote,
      remoteStat: remoteStat,
      localDir: localDir,
      wipeTarget: false,
      cancellationToken: cancellationToken,
    );
    if (extracted != null) {
      final mergedEntries = await _zipCodec.collectDirectoryEntries(
        sourceDir: localDir,
        useSyncPackFilter: true,
      );
      final mergedHash = await _zipCodec.computeEntriesHash(mergedEntries);
      await _syncStateStore.save(
        resourceWireName,
        PackageSyncState(
          configScope: scope,
          lastUploadedHash: saved?.configScope == scope
              ? saved?.lastUploadedHash
              : null,
          remoteFingerprint: remoteStat?.fingerprint,
          localCacheHash: mergedHash,
          cacheMatchesRemote: false,
        ),
      );
      onProgress?.call(1, 1);
      return extracted;
    }

    debugPrint('未找到 $zipRemote，回退旧目录树合并');
    final staging = await WritableTemp.createDir(
      'mcp_hub_merge_legacy_$resourceWireName',
    );
    try {
      await _pullLegacyTree(
        client: client,
        remoteDir: remoteResourceDir(config, resourceWireName, targetWireName),
        localDir: staging.path,
        onProgress: onProgress,
        cancellationToken: cancellationToken,
      );
      await io.Directory(localDir).create(recursive: true);
      if (!await staging.exists()) {
        onProgress?.call(1, 1);
        return const SkillFolderTransferResult(fileCount: 0);
      }
      final copied = await _folderCopy.copyContents(
        sourceDir: staging.path,
        targetDir: localDir,
      );
      onProgress?.call(1, 1);
      return SkillFolderTransferResult(fileCount: copied.copiedFiles);
    } finally {
      try {
        if (await staging.exists()) await staging.delete(recursive: true);
      } catch (_) {}
    }
  }

  /// 将本地目录打成固定名 zip 覆盖上传。
  Future<int> pushFolder({
    required Client client,
    required WebDavConfig config,
    required String resourceWireName,
    required String localDir,
    void Function(int done, int total)? onProgress,
    SyncCancellationToken? cancellationToken,
  }) async {
    final result = await pushFolderDetailed(
      client: client,
      config: config,
      resourceWireName: resourceWireName,
      localDir: localDir,
      onProgress: onProgress,
      cancellationToken: cancellationToken,
    );
    return result.fileCount;
  }

  Future<SkillFolderPushResult> pushFolderDetailed({
    required Client client,
    required WebDavConfig config,
    required String resourceWireName,
    required String localDir,
    bool force = false,
    void Function(int done, int total)? onProgress,
    SyncCancellationToken? cancellationToken,
  }) async {
    cancellationToken?.throwIfCancelled();
    _lastPushSkippedByResource.remove(resourceWireName);
    onProgress?.call(0, 2);
    final local = io.Directory(localDir);
    if (!await local.exists()) {
      await local.create(recursive: true);
    }

    final entries = await _zipCodec.collectDirectoryEntries(
      sourceDir: localDir,
      useSyncPackFilter: true,
    );
    cancellationToken?.throwIfCancelled();
    for (var i = 0; i < entries.length; i++) {
      final e = entries[i];
      if (e.relativePath.split('/').last.toLowerCase() == 'hooks.json') {
        entries[i] = ZipSourceEntry(
          relativePath: e.relativePath,
          bytes: PortableJson.hooks(
            e.bytes ?? await io.File(e.filePath!).readAsBytes(),
          ),
        );
      }
    }
    if (entries.isEmpty) {
      _lastPushSkippedByResource[resourceWireName] = true;
      return const SkillFolderPushResult(fileCount: 0, skipped: true);
    }
    final localHash = await _zipCodec.computeEntriesHash(entries);
    cancellationToken?.throwIfCancelled();
    final scope = PackageSyncStateStore.scopeFor(config);
    final remoteZip = remoteResourceZip(config, resourceWireName);
    final saved = _syncStateStore.get(resourceWireName);

    if (!force &&
        saved != null &&
        saved.configScope == scope &&
        saved.lastUploadedHash == localHash &&
        saved.remoteFingerprint != null) {
      final remoteStat = await _safeReadRemoteStat(client, remoteZip);
      cancellationToken?.throwIfCancelled();
      if (remoteStat?.fingerprint != null &&
          remoteStat!.fingerprint == saved.remoteFingerprint) {
        _lastPushSkippedByResource[resourceWireName] = true;
        onProgress?.call(2, 2);
        return SkillFolderPushResult(fileCount: entries.length, skipped: true);
      }
    }

    final meta = ZipPackageMeta(uploadedAt: DateTime.now().toUtc());
    final packed = await _zipCodec.packEntriesToBytes(
      entries: entries,
      extraEntries: {ZipPackageMeta.entryName: meta.toUtf8Json()},
    );
    cancellationToken?.throwIfCancelled();
    onProgress?.call(1, 2);
    final saveSize = await UploadSizeWarnings.prepare(config, remoteZip, packed.bytes);
    cancellationToken?.throwIfCancelled();
    await _zipTransfer.uploadBytes(
      client: client,
      bytes: packed.bytes,
      remotePath: remoteZip,
    );
    final afterStat = await _safeReadRemoteStat(
      client,
      remoteZip,
      forceRefresh: true,
    );
    await _syncStateStore.save(
      resourceWireName,
      PackageSyncState(
        configScope: scope,
        lastUploadedHash: localHash,
        remoteFingerprint: afterStat?.fingerprint,
        localCacheHash: saved?.configScope == scope
            ? saved?.localCacheHash
            : null,
        cacheMatchesRemote: saved?.configScope == scope
            ? (saved?.cacheMatchesRemote ?? false)
            : false,
      ),
    );
    await saveSize();
    _lastPushSkippedByResource[resourceWireName] = false;
    onProgress?.call(2, 2);
    return SkillFolderPushResult(fileCount: packed.fileCount);
  }

  Future<SkillFolderTransferResult?> _downloadZipToDir({
    required Client client,
    required String remoteZip,
    required RemoteFileStat? remoteStat,
    required String localDir,
    required bool wipeTarget,
    SyncCancellationToken? cancellationToken,
  }) async {
    cancellationToken?.throwIfCancelled();
    final remoteModified =
        remoteStat?.modifiedAt ??
        await _zipTransfer.readRemoteModifiedAt(
          client: client,
          remotePath: remoteZip,
        );
    cancellationToken?.throwIfCancelled();
    final bytes = await _zipTransfer.downloadBytes(
      client: client,
      remotePath: remoteZip,
    );
    cancellationToken?.throwIfCancelled();
    if (bytes == null) return null;
    final extracted = await _zipCodec.extractBytesWithMeta(
      zipBytes: bytes,
      targetDir: localDir,
      wipeTarget: wipeTarget,
      computeDirHash: wipeTarget,
      useSyncPackFilterForHash: wipeTarget,
    );
    return SkillFolderTransferResult(
      fileCount: extracted.fileCount,
      uploadedAt: extracted.meta?.uploadedAt ?? remoteModified,
      dirHash: extracted.dirHash,
    );
  }

  Future<RemoteFileStat?> _safeReadRemoteStat(
    Client client,
    String remotePath, {
    bool forceRefresh = false,
  }) async {
    try {
      return await _zipTransfer.readRemoteStat(
        client: client,
        remotePath: remotePath,
        forceRefresh: forceRefresh,
      );
    } catch (_) {
      return null;
    }
  }

  /// 旧 `{remote}/{resource}/cursor` 目录树，仅当压缩包不存在时使用。
  Future<int> _pullLegacyTree({
    required Client client,
    required String remoteDir,
    required String localDir,
    void Function(int done, int total)? onProgress,
    SyncCancellationToken? cancellationToken,
  }) async {
    if (await io.FileSystemEntity.isLink(localDir)) {
      throw FormatException('Linked destination: $localDir');
    }
    final target = io.Directory(localDir);
    await target.parent.create(recursive: true);
    final suffix =
        '${DateTime.now().microsecondsSinceEpoch}_${Random().nextInt(1 << 30)}';
    io.Directory staging;
    try {
      staging = io.Directory(
        p.join(target.parent.path, '.mcp_hub_legacy_$suffix'),
      )..createSync(recursive: true);
    } on io.FileSystemException {
      staging = await WritableTemp.createDir('mcp_hub_legacy_stage');
    }

    io.Directory? bak;
    try {
      final files = <({String remote, String local})>[];
      var remoteNotFound = false;
      try {
        await _collectRemoteFiles(
          client,
          remoteDir,
          staging.path,
          staging.path,
          files,
        );
      } catch (error) {
        final message = error.toString().toLowerCase();
        if (message.contains('404') ||
            message.contains('not found') ||
            message.contains('no such file')) {
          debugPrint('Skill 远端目录不存在，已创建空缓存：$remoteDir');
          remoteNotFound = true;
        } else {
          rethrow;
        }
      }

      if (!remoteNotFound) {
        onProgress?.call(0, files.length);
        var done = 0;
        for (final file in files) {
          cancellationToken?.throwIfCancelled();
          await ResilientFileOps.assertNoSymlinkBetween(
            rootDir: staging.path,
            targetPath: file.local,
          );
          await io.File(file.local).parent.create(recursive: true);
          await client.read2File(file.remote, file.local);
          done += 1;
          onProgress?.call(done, files.length);
        }
      } else {
        onProgress?.call(0, 0);
      }

      final targetExists = await target.exists();
      if (targetExists) {
        bak = io.Directory(
          p.join(target.parent.path, '.mcp_hub_legacy_bak_$suffix'),
        );
        await ResilientFileOps.withLockRetry(
          () => target.rename(bak!.path),
          delaysMs: ResilientFileOps.fastLockRetryDelaysMs,
        );
      }
      try {
        await ResilientFileOps.withLockRetry(
          () => staging.rename(target.path),
          delaysMs: ResilientFileOps.fastLockRetryDelaysMs,
        );
      } on io.FileSystemException {
        try {
          await _copyStagingTree(staging.path, target.path);
        } catch (_) {
          if (bak != null && await bak.exists()) {
            try {
              if (await target.exists()) {
                await ResilientFileOps.deleteEntityResilient(
                  target,
                  delaysMs: ResilientFileOps.fastLockRetryDelaysMs,
                );
              }
              await bak.rename(target.path);
            } catch (_) {}
          }
          rethrow;
        }
      }
      if (bak != null && await bak.exists()) {
        try {
          await ResilientFileOps.deleteEntityResilient(
            bak,
            delaysMs: ResilientFileOps.fastLockRetryDelaysMs,
          );
        } catch (_) {}
      }
      return remoteNotFound ? 0 : files.length;
    } finally {
      try {
        if (await staging.exists()) {
          await ResilientFileOps.deleteEntityResilient(
            staging,
            delaysMs: ResilientFileOps.fastLockRetryDelaysMs,
          );
        }
      } catch (_) {}
    }
  }

  Future<void> _copyStagingTree(String srcDir, String dstDir) async {
    await io.Directory(dstDir).create(recursive: true);
    final copied = await _folderCopy.copyContents(
      sourceDir: srcDir,
      targetDir: dstDir,
    );
    if (copied.copiedFiles < 0) {
      throw const io.FileSystemException('Failed to copy staged tree');
    }
  }

  Future<void> _collectRemoteFiles(
    Client client,
    String remoteDir,
    String localRoot,
    String localDir,
    List<({String remote, String local})> files,
  ) async {
    final canonicalLocalRoot = p.canonicalize(localRoot);
    final entries = await client.readDir(remoteDir);
    for (final entry in entries) {
      final name = entry.name;
      if (name == null || name.isEmpty || name == '.' || name == '..') {
        continue;
      }
      final trimmedName = entry.isDir == true && name.endsWith('/')
          ? name.substring(0, name.length - 1)
          : name;
      final segments = safeZipRelativeSegments(trimmedName);
      if (segments == null) {
        throw FormatException('Unsafe remote path: $name');
      }
      final hasDisallowedDot = segments.asMap().entries.any((item) {
        final isLast = item.key == segments.length - 1;
        final seg = item.value;
        if (!seg.startsWith('.')) return false;
        return !(isLast &&
            entry.isDir != true &&
            SyncPackFilter.isAllowedDotEntry(seg));
      });
      if (hasDisallowedDot) {
        continue;
      }

      final remotePath = entry.path ?? _joinRemote(remoteDir, trimmedName);
      final localPath = p.joinAll([localDir, ...segments]);
      if (!p.isWithin(canonicalLocalRoot, p.canonicalize(localPath))) {
        throw FormatException('Remote entry escapes local root: $name');
      }
      await ResilientFileOps.assertNoSymlinkBetween(
        rootDir: localRoot,
        targetPath: localPath,
      );

      if (entry.isDir == true) {
        if (segments.any(SyncPackFilter.shouldSkipSegment)) continue;
        await io.Directory(localPath).create(recursive: true);
        await _collectRemoteFiles(
          client,
          remotePath,
          localRoot,
          localPath,
          files,
        );
      } else {
        final fileName = segments.last;
        if (!SyncPackFilter.isAllowedDotEntry(fileName) &&
            SyncPackFilter.shouldSkipFileName(fileName)) {
          continue;
        }
        files.add((remote: remotePath, local: localPath));
      }
    }
  }

  String _joinRemote(String dir, String name) {
    final base = dir.replaceAll(RegExp(r'/+$'), '');
    return '$base/$name';
  }
}

import 'dart:async';
import 'dart:collection';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../../common/agent_platforms.dart';
import '../../common/app_locale.dart';
import '../../common/package_time.dart';
import '../../common/resilient_file_ops.dart';
import '../../common/sync_progress.dart';
import '../../common/writable_temp.dart';
import '../../services/mcp_paths.dart';
import '../../webdav/upload_size_warnings.dart';
import '../../webdav/package_sync_state_store.dart';
import '../../webdav/package_version_store.dart';
import '../../webdav/webdav_config.dart';
import '../sync_status/sync_status.dart';
import 'agent_resource_kind.dart';
import 'convert/cursor_to_codex_agents_converter.dart';
import 'convert/cursor_to_codex_hooks_converter.dart';
import 'convert/cursor_to_codex_skill_converter.dart';
import 'convert/cursor_to_opencode_converter.dart';
import 'cursor_hooks_bundle.dart';
import 'resource_conversion.dart';
import 'skill_folder_copy.dart';
import 'skill_sync_result.dart';
import 'skill_target.dart';
import 'skill_webdav_folder_sync.dart';
import 'cursor_conversion.dart';
import 'convert/cursor_rule_markdown.dart';

export 'skill_sync_result.dart';

/// Agent 资源同步：
/// - 下载：远端固定名 zip 解压覆盖到本机缓存（不碰正式目录）
/// - 合并：远端 zip 解压后合并复制到缓存（覆盖同名，不删本地多余项）
/// - 覆盖：缓存 → 正式 Cursor
/// - 上传：正式 Cursor 打成固定名 zip 覆盖远端
/// - 转换：正式 Cursor → Codex / OpenCode
class SkillSyncService extends ChangeNotifier {
  SkillSyncService({
    required this._loadConfig,
    SkillWebDavFolderSync? folderSync,
    SkillFolderCopy? folderCopy,
    CursorToCodexSkillConverter? skillConverter,
    CursorToCodexAgentsConverter? agentsConverter,
    CursorToOpenCodeConverter? openCodeConverter,
    CursorToCodexHooksConverter? hooksConverter,
    CursorHooksBundle? hooksBundle,
    PackageVersionStore? versionStore,
    PackageSyncStateStore? syncStateStore,
    this._attemptStore,
    @visibleForTesting this.cachePathResolver,
    @visibleForTesting this.deployPathResolver,
  }) : _folderSync =
           folderSync ??
           SkillWebDavFolderSync(syncStateStore: syncStateStore),
       _folderCopy = folderCopy ?? const SkillFolderCopy(),
       _hooksBundle = hooksBundle ?? const CursorHooksBundle(),
       _conversion = ResourceConversion(
         skillConverter: skillConverter ?? const CursorToCodexSkillConverter(),
         agentsConverter:
             agentsConverter ?? const CursorToCodexAgentsConverter(),
         openCodeConverter:
             openCodeConverter ?? const CursorToOpenCodeConverter(),
         hooksConverter: hooksConverter ?? const CursorToCodexHooksConverter(),
       ),
       _versionStore = versionStore ?? PackageVersionStore();
  final Future<WebDavConfig> Function() _loadConfig;
  final SkillWebDavFolderSync _folderSync;
  final SkillFolderCopy _folderCopy;
  final CursorHooksBundle _hooksBundle;
  final ResourceConversion _conversion;
  final CursorConversion _cursorConversion = const CursorConversion();
  final PackageVersionStore _versionStore;
  final LastSyncAttemptStore? _attemptStore;
  final String? Function(AgentResourceKind resource, SkillTarget target)?
  cachePathResolver;
  final String? Function(AgentResourceKind resource, SkillTarget target)?
  deployPathResolver;

  SkillSyncStatus status = SkillSyncStatus.idle;
  String? lastError;
  String? lastMessage;
  DateTime? lastSyncedAt;
  final Map<AgentResourceKind, DateTime> packageUploadedAt = {};
  SkillTarget? lastTarget;
  AgentResourceKind? lastResource;
  SyncProgress? progress;
  SyncCancellationToken? _activeCancellationToken;
  SyncCancellationToken? get activeCancellationToken => _activeCancellationToken;
  String? bulkFailure;
  final Map<AgentResourceKind, String> resourceFailures = {};
  DateTime? _progressStamp;
  static String get _codexNotOnWebDavMessage => tr(
    'WebDAV 仅下载/上传 Antigravity（~/.gemini）主源目录；其余客户端由本机从 Antigravity 转换生成，'
        '请使用「转换」或先将缓存「应用到 Antigravity」',
    'WebDAV only downloads/uploads Antigravity (~/.gemini) directories; other clients are generated locally from Antigravity. '
        'Use “Convert”, or first “Apply to Antigravity” from the cache.',
  );
  String? cachePathFor(SkillTarget target) => switch (target) {
    SkillTarget.antigravity => McpPaths.antigravitySkillsCachePath,
    SkillTarget.cursor => McpPaths.cursorSkillsCachePath,
    SkillTarget.codex => McpPaths.codexSkillsCachePath,
    SkillTarget.openCode => McpPaths.openCodeSkillsPath,
  };
  String? deployPathFor(SkillTarget target) => switch (target) {
    SkillTarget.cursor => McpPaths.cursorSkillsPath,
    SkillTarget.codex => McpPaths.codexSkillsPath,
    SkillTarget.openCode => McpPaths.openCodeSkillsPath,
    SkillTarget.antigravity => McpPaths.antigravitySkillsPath,
  };
  String? resourceCachePathFor(
    AgentResourceKind resource,
    SkillTarget target,
  ) =>
      cachePathResolver?.call(resource, target) ??
      McpPaths.resourceCachePath(resource.wireName, target.wireName);
  String? resourceDeployPathFor(
    AgentResourceKind resource,
    SkillTarget target,
  ) =>
      deployPathResolver?.call(resource, target) ??
      switch ((resource, target)) {
    (_, SkillTarget.antigravity) => AgentPlatforms.localResourcePath(
      resource,
      target,
    ),
    (AgentResourceKind.skill, SkillTarget.cursor) => McpPaths.cursorSkillsPath,
    (AgentResourceKind.skill, SkillTarget.codex) => McpPaths.codexSkillsPath,
    (AgentResourceKind.command, SkillTarget.cursor) =>
      McpPaths.cursorCommandsPath,
    (AgentResourceKind.command, SkillTarget.codex) =>
      McpPaths.codexCommandsPath,
    (AgentResourceKind.rule, SkillTarget.cursor) => McpPaths.cursorRulesPath,
    (AgentResourceKind.rule, SkillTarget.codex) => McpPaths.codexAgentsMdPath,
    (AgentResourceKind.skill, SkillTarget.openCode) =>
      McpPaths.openCodeSkillsPath,
    (AgentResourceKind.rule, SkillTarget.openCode) =>
      McpPaths.openCodeConfigDirectory,
    (AgentResourceKind.command, SkillTarget.openCode) =>
      McpPaths.openCodeCommandsPath,
    (AgentResourceKind.hook, SkillTarget.cursor) => McpPaths.cursorHooksPath,
    (AgentResourceKind.hook, SkillTarget.codex) => McpPaths.codexHooksPath,
    (AgentResourceKind.hook, SkillTarget.openCode) => null,
  };

  DateTime? uploadedAtFor(AgentResourceKind resource) =>
      packageUploadedAt[resource];

  void hydratePackageUploadedAt(Map<String, DateTime> times) {
    packageUploadedAt.clear();
    for (final kind in AgentResourceKind.values) {
      final time = times[kind.wireName];
      if (time != null) packageUploadedAt[kind] = time;
    }
  }

  Future<DateTime?> peekRemoteUploadedAt(AgentResourceKind resource) async {
    final config = await _loadConfig();
    if (!config.enabled || !config.isConfigured) return null;
    final client = _folderSync.clientFor(config);
    if (client == null) return null;
    return _folderSync.peekRemoteUploadedAt(
      client: client,
      config: config,
      resourceWireName: resource.wireName,
    );
  }

  /// 从 WebDAV 下载 Cursor Skill 到本机缓存（不覆盖正式目录）。
  Future<SkillSyncResult> syncFromWebDav(SkillTarget target) async {
    return syncResourceFromWebDav(AgentResourceKind.skill, target);
  }

  Future<SkillSyncResult> syncResourceFromWebDav(
    AgentResourceKind resource,
    SkillTarget target,
  ) async {
    if (!resource.supportsWebDav(target)) {
      return SkillSyncResult(
        ok: false,
        target: target,
        message: _codexNotOnWebDavMessage,
      );
    }
    return _run(
      resource,
      target,
      () => _doSyncOne(resource, target),
      activity: tr('下载', 'Download'),
    );
  }

  /// 从 WebDAV 下载 Cursor 到本机缓存（压缩包解压后覆盖缓存）。
  Future<SkillSyncResult> syncResourceToAllTargets(
    AgentResourceKind resource,
  ) async {
    return _forEachWebDavTarget(
      resource: resource,
      activity: tr('下载', 'Download'),
      emptyMessage: tr('没有可下载 ${resource.label} 的客户端', 'No client can download ${resource.label}'),
      each: _doSyncOne,
    );
  }

  /// 从 WebDAV 合并 Cursor 资源到本机缓存（压缩包解压后合并复制）。
  Future<SkillSyncResult> mergeResourceFromWebDav(
    AgentResourceKind resource,
    SkillTarget target,
  ) async {
    if (!resource.supportsWebDav(target)) {
      return SkillSyncResult(
        ok: false,
        target: target,
        message: _codexNotOnWebDavMessage,
      );
    }
    return _run(
      resource,
      target,
      () => _doMergeOne(resource, target),
      activity: tr('合并', 'Merge'),
    );
  }

  Future<SkillSyncResult> mergeResourceToAllTargets(
    AgentResourceKind resource,
  ) async {
    return _forEachWebDavTarget(
      resource: resource,
      activity: tr('合并', 'Merge'),
      emptyMessage: tr('没有可合并 ${resource.label} 的客户端', 'No client can merge ${resource.label}'),
      each: _doMergeOne,
    );
  }

  /// 把本机 Cursor 正式目录全量镜像上传到 WebDAV（不经缓存）。
  Future<SkillSyncResult> pushToWebDav(SkillTarget target) async {
    return pushResourceToWebDav(AgentResourceKind.skill, target);
  }

  Future<SkillSyncResult> pushResourceToWebDav(
    AgentResourceKind resource,
    SkillTarget target,
  ) async {
    if (!resource.supportsWebDav(target)) {
      return SkillSyncResult(
        ok: false,
        target: target,
        message: _codexNotOnWebDavMessage,
      );
    }
    return _run(
      resource,
      target,
      () => _doPushOne(resource, target),
      activity: tr('上传', 'Upload'),
    );
  }

  /// 把该资源的本机 Cursor 目录打成固定名 zip 覆盖上传。
  Future<SkillSyncResult> pushResourceToAllTargets(
    AgentResourceKind resource,
  ) async {
    return _forEachWebDavTarget(
      resource: resource,
      activity: tr('上传', 'Upload'),
      emptyMessage: tr('没有可上传 ${resource.label} 的客户端', 'No client can upload ${resource.label}'),
      each: _doPushOne,
    );
  }

  /// 一次性从 WebDAV 下载全部 Agent 资源到本机缓存（压缩包覆盖缓存）。
  Future<SkillSyncResult> syncAllResourcesFromWebDav() async {
    return _forEachWebDavTarget(
      resource: null,
      activity: tr('下载', 'Download'),
      emptyMessage: tr('没有可下载的资源', 'No resources can be downloaded'),
      each: _doSyncOne,
    );
  }

  /// 一次性从 WebDAV 合并全部 Agent 资源到本机缓存。
  Future<SkillSyncResult> mergeAllResourcesFromWebDav() async {
    return _forEachWebDavTarget(
      resource: null,
      activity: tr('合并', 'Merge'),
      emptyMessage: tr('没有可合并的资源', 'No resources can be merged'),
      each: _doMergeOne,
    );
  }

  /// 一次性把全部 Agent 资源打成固定名 zip 覆盖上传（不经缓存）。
  Future<SkillSyncResult> pushAllResourcesToWebDav() async {
    return _forEachWebDavTarget(
      resource: null,
      activity: tr('上传', 'Upload'),
      emptyMessage: tr('没有可上传的资源', 'No resources can be uploaded'),
      each: _doPushOne,
    );
  }

  /// 仅把本机 Skill 缓存全量镜像到客户端正式目录（不访问 WebDAV）。
  Future<SkillSyncResult> deployFromCache(SkillTarget target) async {
    return applyResourceFromCache(AgentResourceKind.skill, target: target);
  }

  /// 把缓存全量镜像到正式 Antigravity 主源（不自动转换；请用「转换」）。
  Future<SkillSyncResult> applyResourceFromCache(
    AgentResourceKind resource, {
    SkillTarget target = SkillTarget.antigravity,
  }) async {
    if (!resource.supportsWebDav(target) && target != SkillTarget.antigravity) {
      return SkillSyncResult(
        ok: false,
        target: target,
        message: _codexNotOnWebDavMessage,
      );
    }
    return _run(
      resource,
      target,
      () => _doApplyOne(resource, target),
      activity: tr('应用', 'Apply'),
    );
  }

  /// 把全部资源的 Cursor 缓存全量镜像到正式目录（不自动转换）。
  Future<SkillSyncResult> applyAllResourcesFromCache() async {
    return _forEachWebDavTarget(
      resource: null,
      activity: tr('应用', 'Apply'),
      emptyMessage: tr('没有可应用的资源', 'No resources can be applied'),
      each: _doApplyOne,
    );
  }

  /// 以本机 Cursor 目录为源，转换单个资源到指定目标。
  ///
  /// 不依赖 WebDAV，也不读取缓存。Skill 整包镜像后再按目标格式转换
  ///（Codex：`agents/openai.yaml`；OpenCode：`SKILL.md` frontmatter）；
  /// Rule → `AGENTS.md`。Command 暂无 Codex 对等目录。
  Future<SkillSyncResult> convertFromCursor(
    AgentResourceKind resource, {
    SkillTarget target = SkillTarget.codex,
  }) async {
    return _run(resource, target, () async {
      if (!McpPaths.isDesktopSupported) {
        throw StateError(
          tr('当前平台不支持目录转换', 'Directory conversion is not supported on this platform'),
        );
      }
      if (target == SkillTarget.openCode) {
        return _conversion.convertOpenCode(resource);
      }
      if (target == SkillTarget.cursor) {
        return _cursorConversion.convert(resource);
      }
      if (target == SkillTarget.antigravity) {
        return SkillSyncResult(
          ok: false,
          target: target,
          message: tr(
            'Antigravity 是权威主源，不作为下游转换目标',
            'Antigravity is the authoritative primary source and is not a conversion target',
          ),
        );
      }
      if (!target.hasConfirmedConversionFormat) {
        return _unsupportedTarget(target);
      }
      return _conversion.convertCodex(resource);
    }, activity: tr('转换', 'Convert'));
  }

  /// 以本机 Antigravity 正式目录为源，转换单个资源到全部可转换目标（不碰缓存）。
  Future<SkillSyncResult> convertResourceToAllTargets(
    AgentResourceKind resource,
  ) async {
    return _run(resource, SkillTarget.antigravity, () async {
      if (!McpPaths.isDesktopSupported) {
        throw StateError(
          tr('当前平台不支持目录转换', 'Directory conversion is not supported on this platform'),
        );
      }
      return _convertResourceToTargets(resource);
    }, activity: tr('转换', 'Convert'));
  }

  Future<SkillSyncResult> _convertResourceToTargets(
    AgentResourceKind resource,
  ) async {
    final tasks = <({String label, Future<SkillSyncResult> Function() run})>[
      if (resource.canConvertToCodex)
        (label: 'Codex', run: () => _conversion.convertCodex(resource)),
      if (resource.canConvertTo(SkillTarget.openCode))
        (
          label: 'OpenCode',
          run: () => _conversion.convertOpenCode(resource),
        ),
      if (resource.canConvertToCursor)
        (label: 'Cursor', run: () => _cursorConversion.convert(resource)),
    ];

    if (tasks.isEmpty) {
      return SkillSyncResult(
        ok: false,
        target: SkillTarget.antigravity,
        message: tr(
          '${resource.label} 暂无可转换目标',
          'No conversion target is available for ${resource.label}',
        ),
      );
    }

    final outcomes = List<({SkillSyncResult? result, Object? error})?>.filled(
      tasks.length,
      null,
    );
    var completed = 0;
    final queue = Queue<int>.from(List.generate(tasks.length, (i) => i));
    final workerCount = tasks.length < 4 ? tasks.length : 4;
    _reportProgress(
      tr('正在转换 ${resource.label}', 'Converting ${resource.label}'),
      0,
      tasks.length,
    );

    Future<void> worker() async {
      while (queue.isNotEmpty) {
        _activeCancellationToken?.throwIfCancelled();
        final index = queue.removeFirst();
        final task = tasks[index];
        try {
          final res = await task.run();
          outcomes[index] = (result: res, error: null);
        } catch (error) {
          outcomes[index] = (result: null, error: error);
        } finally {
          completed += 1;
          _reportProgress(
            tr('正在转换 ${resource.label}', 'Converting ${resource.label}'),
            completed,
            tasks.length,
          );
        }
      }
    }

    await Future.wait(List.generate(workerCount, (_) => worker()));

    final parts = <String>[];
    var deployedFiles = 0;
    var packageCount = 0;
    var allOk = true;
    for (var i = 0; i < tasks.length; i++) {
      final task = tasks[i];
      final outcome = outcomes[i]!;
      if (outcome.error != null) {
        final error = outcome.error!;
        allOk = false;
        parts.add(
          tr('${task.label}：失败（$error）', '${task.label}: failed ($error)'),
        );
        debugPrint('${resource.label} 转换 ${task.label} 失败: $error');
      } else {
        final res = outcome.result!;
        deployedFiles += res.deployedFiles;
        packageCount += res.packageCount;
        parts.add(res.message);
        if (!res.ok) allOk = false;
      }
    }

    return SkillSyncResult(
      ok: allOk,
      target: SkillTarget.antigravity,
      deployedFiles: deployedFiles,
      packageCount: packageCount,
      message: parts.join(tr('；', '; ')),
    );
  }

  /// 一键转换全部可转换资源（Antigravity → Cursor / Codex / OpenCode）。
  Future<SkillSyncResult> convertAllFromCursor() async {
    return _run(null, SkillTarget.antigravity, () async {
      if (!McpPaths.isDesktopSupported) {
        throw StateError(
          tr('当前平台不支持目录转换', 'Directory conversion is not supported on this platform'),
        );
      }
      var deployedFiles = 0;
      var packageCount = 0;
      final parts = <String>[];
      var allOk = true;
      for (final resource in AgentResourceKind.values) {
        _activeCancellationToken?.throwIfCancelled();
        if (!resource.canConvertToCodex &&
            !resource.canConvertTo(SkillTarget.openCode) &&
            !resource.canConvertToCursor) {
          continue;
        }
        try {
          final one = await _convertResourceToTargets(resource);
          deployedFiles += one.deployedFiles;
          packageCount += one.packageCount;
          parts.add(one.message);
          if (!one.ok) allOk = false;
        } on SyncCancelledException {
          rethrow;
        } catch (error) {
          allOk = false;
          parts.add(tr('${resource.label}：失败（$error）', '${resource.label}: failed ($error)'));
          debugPrint('转换全部 ${resource.label} 失败: $error');
        }
      }
        return SkillSyncResult(
          ok: allOk,
          target: SkillTarget.antigravity,
          deployedFiles: deployedFiles,
          packageCount: packageCount,
          message: parts.isEmpty
              ? tr('没有可转换的资源', 'No resources can be converted')
              : parts.join(tr('；', '; ')),
        );
    }, activity: tr('转换', 'Convert'));
  }

  SkillSyncResult _unsupportedTarget(SkillTarget target) => SkillSyncResult(
    ok: false,
    target: target,
    message: tr(
      '${target.label} 暂无可用转换器，未写入文件',
      'No converter is available for ${target.label}; no files were written',
    ),
  );

  /// 仅下载到缓存目录：用远端压缩包覆盖缓存，不触碰正式配置。
  Future<SkillSyncResult> _doSyncOne(
    AgentResourceKind resource,
    SkillTarget target,
  ) async {
    final config = await _loadConfig();
    if (!config.enabled || !config.isConfigured) {
      throw StateError(tr('请先配置并启用 WebDAV', 'Configure and enable WebDAV first'));
    }
    final cachePath = resourceCachePathFor(resource, target);
    if (cachePath == null) {
      throw StateError(
        tr('${target.label} 不支持 ${resource.label} 下载', '${target.label} does not support downloading ${resource.label}'),
      );
    }
    final client = _folderSync.clientFor(config);
    if (client == null) {
      throw StateError(tr('WebDAV 未配置完整', 'WebDAV is not fully configured'));
    }
    final pulled = await _folderSync.pullFolder(
      client: client,
      config: config,
      resourceWireName: resource.wireName,
      targetWireName: target.wireName,
      localDir: cachePath,
      onProgress: (done, total) =>
          _reportProgress(tr('正在下载 ${resource.label}', 'Downloading ${resource.label}'), done, total),
      cancellationToken: _activeCancellationToken,
    );
    await _rememberPackageUploadedAt(resource, pulled.uploadedAt);
    final packages = resource == AgentResourceKind.skill
        ? await _folderCopy.countSkillPackages(cachePath)
        : 0;
    final versionHint = pulled.uploadedAt == null
        ? ''
        : tr(
            '（远端版本 ${formatPackageTime(pulled.uploadedAt)}）',
            ' (remote version ${formatPackageTime(pulled.uploadedAt)})',
          );
    final noOp = pulled.fileCount == 0 && pulled.uploadedAt == null;
    final skipHint = pulled.skipped ? tr('（无变动已跳过）', ' (unchanged, skipped)') : '';
    return SkillSyncResult(
      ok: true,
      target: target,
      pulledFiles: pulled.skipped ? 0 : pulled.fileCount,
      packageCount: packages,
      recordAttempt: !noOp && !pulled.skipped,
      message: pulled.skipped
          ? tr(
              '${target.label} ${resource.label} 无变动，已跳过下载$skipHint（本地缓存 ${pulled.fileCount} 个文件）',
              '${target.label} ${resource.label} unchanged; download skipped (${pulled.fileCount} cached files)',
            )
          : tr(
              '已将 ${target.label} ${resource.label} 压缩包下载到缓存：'
                  '${pulled.fileCount} 个文件'
                  '${resource == AgentResourceKind.skill ? '（约 $packages 个 Skill 包）' : ''}'
                  '$versionHint'
                  ' → $cachePath（正式目录未动，请按需点击「应用到 Antigravity」）',
              'Downloaded the ${target.label} ${resource.label} archive to the cache: '
                  '${pulled.fileCount} files'
                  '${resource == AgentResourceKind.skill ? ' (about $packages Skill packages)' : ''}'
                  '$versionHint'
                  ' → $cachePath (Antigravity folder unchanged; use “Apply to Antigravity”)',
            ),
    );
  }

  /// 下载压缩包后合并到缓存（覆盖同名，不删除缓存中多余项）。
  Future<SkillSyncResult> _doMergeOne(
    AgentResourceKind resource,
    SkillTarget target,
  ) async {
    final config = await _loadConfig();
    if (!config.enabled || !config.isConfigured) {
      throw StateError(tr('请先配置并启用 WebDAV', 'Configure and enable WebDAV first'));
    }
    final cachePath = resourceCachePathFor(resource, target);
    if (cachePath == null) {
      throw StateError(
        tr('${target.label} 不支持 ${resource.label} 合并', '${target.label} does not support merging ${resource.label}'),
      );
    }
    final client = _folderSync.clientFor(config);
    if (client == null) {
      throw StateError(tr('WebDAV 未配置完整', 'WebDAV is not fully configured'));
    }
    // Seed unsynced local official Cursor items into cache first so that a
    // subsequent "Apply to Cursor" mirror never deletes local-only additions.
    final cacheExistedBeforeSeed = await Directory(cachePath).exists();
    await _seedCacheFromOfficialCursor(resource, target, cachePath);
    final merged = await _folderSync.mergeFolder(
      client: client,
      config: config,
      resourceWireName: resource.wireName,
      targetWireName: target.wireName,
      localDir: cachePath,
      allowSkipIfRemoteUnchanged: cacheExistedBeforeSeed,
      onProgress: (done, total) =>
          _reportProgress(tr('正在合并 ${resource.label}', 'Merging ${resource.label}'), done, total),
      cancellationToken: _activeCancellationToken,
    );
    await _rememberPackageUploadedAt(resource, merged.uploadedAt);
    final packages = resource == AgentResourceKind.skill
        ? await _folderCopy.countSkillPackages(cachePath)
        : 0;
    final versionHint = merged.uploadedAt == null
        ? ''
        : tr(
            '（远端版本 ${formatPackageTime(merged.uploadedAt)}）',
            ' (remote version ${formatPackageTime(merged.uploadedAt)})',
          );
    return SkillSyncResult(
      ok: true,
      target: target,
      pulledFiles: merged.skipped ? 0 : merged.fileCount,
      packageCount: packages,
      recordAttempt: !merged.skipped,
      message: merged.skipped
          ? tr(
              '远端 ${target.label} ${resource.label} 无变动，已跳过下载（已保留本地缓存与增量项）',
              'Remote ${target.label} ${resource.label} unchanged; download skipped (local cache & additions kept)',
            )
          : tr(
              '已将 ${target.label} ${resource.label} 合并到缓存：'
                  '写入 ${merged.fileCount} 个文件'
                  '${resource == AgentResourceKind.skill ? '（约 $packages 个 Skill 包）' : ''}'
                  '$versionHint'
                  ' → $cachePath（保留缓存原有项；正式目录未动）',
              'Merged ${target.label} ${resource.label} into the cache: '
                  '${merged.fileCount} files written'
                  '${resource == AgentResourceKind.skill ? ' (about $packages Skill packages)' : ''}'
                  '$versionHint'
                  ' → $cachePath (extra cache items were kept; Antigravity folder unchanged)',
            ),
    );
  }

  Future<void> _seedCacheFromOfficialCursor(
    AgentResourceKind resource,
    SkillTarget target,
    String cachePath,
  ) async {
    if (!resource.supportsWebDav(target)) return;
    if (resource == AgentResourceKind.hook) {
      final layout = target == SkillTarget.antigravity
          ? CursorHooksLayout.antigravityUser()
          : CursorHooksLayout.cursorUser();
      if (layout == null) return;
      final hasJson = await File(layout.hooksJsonPath).exists();
      final hasHooksDir = await Directory(layout.hooksDirectoryPath).exists();
      if (!hasJson && !hasHooksDir) return;
      final staging = await WritableTemp.createDir('mcp_hub_hooks_seed');
      try {
        await _hooksBundle.exportFromLayout(
          layout: layout,
          bundleDir: staging.path,
        );
        await _folderCopy.copyContents(
          sourceDir: staging.path,
          targetDir: cachePath,
        );
      } finally {
        try {
          if (await staging.exists()) await staging.delete(recursive: true);
        } catch (_) {}
      }
      return;
    }

    final deployPath = resourceDeployPathFor(resource, target);
    if (deployPath == null) return;
    if (resource == AgentResourceKind.rule && target == SkillTarget.antigravity) {
      final srcFile = File(deployPath);
      if (!await srcFile.exists()) return;
      await ResilientFileOps.copyFileAtomic(
        srcFile,
        File(p.join(cachePath, 'GEMINI.md')),
      );
      return;
    }
    if (!await Directory(deployPath).exists()) return;
    await _folderCopy.copyContents(
      sourceDir: deployPath,
      targetDir: cachePath,
    );
  }

  Future<bool> _dirHasNonDotEntries(String dirPath) async {
    final dir = Directory(dirPath);
    if (!await dir.exists()) return false;
    await for (final entity in dir.list(followLinks: false)) {
      if (!p.basename(entity.path).startsWith('.')) return true;
    }
    return false;
  }

  /// 把缓存全量镜像到正式目录（本地多余也会删除）。
  Future<SkillSyncResult> _doApplyOne(
    AgentResourceKind resource,
    SkillTarget target,
  ) async {
    if (!McpPaths.isDesktopSupported) {
      throw StateError(
        tr('当前平台不支持目录应用', 'Directory application is not supported on this platform'),
      );
    }
    final cachePath = resourceCachePathFor(resource, target);
    if (cachePath == null) {
      throw StateError(
        tr('${target.label} 不支持 ${resource.label} 覆盖', '${target.label} does not support applying ${resource.label}'),
      );
    }
    await Directory(cachePath).create(recursive: true);

    if (resource == AgentResourceKind.hook) {
      final layout = target == SkillTarget.antigravity
          ? CursorHooksLayout.antigravityUser()
          : CursorHooksLayout.cursorUser();
      if (layout == null) {
        throw StateError(
          tr('当前平台不支持 Hook 应用', 'Hook application is not supported on this platform'),
        );
      }
      final cacheHasFiles = await _hooksBundle.countBundleFiles(cachePath) > 0;
      final deployHasFiles =
          await File(layout.hooksJsonPath).exists() ||
          await _dirHasNonDotEntries(layout.hooksDirectoryPath);
      if (!cacheHasFiles && deployHasFiles) {
        return SkillSyncResult(
          ok: true,
          target: target,
          deployedFiles: 0,
          message: tr(
            '缓存中无 ${target.label} Hook 文件，已跳过应用以免清空正式目录（请先下载或合并）',
            'No cached ${target.label} Hook files; skipped apply to avoid wiping the client folder (download or merge first)',
          ),
        );
      }
      final deploy = await _hooksBundle.applyToLayout(
        bundleDir: cachePath,
        layout: layout,
      );
      return SkillSyncResult(
        ok: true,
        target: target,
        deployedFiles: deploy.copiedFiles,
        message: tr(
          '已应用缓存中的 ${target.label} Hook（hooks.json 与 hooks/）：'
              '写入 ${deploy.copiedFiles} 个文件，删除多余 ${deploy.deletedEntries} 项'
              ' → ${layout.hooksJsonPath}'
              '（未自动转换下游；请使用「转换」）',
          'Applied cached ${target.label} Hook files (hooks.json and hooks/): '
              '${deploy.copiedFiles} files written, ${deploy.deletedEntries} extra items removed'
              ' → ${layout.hooksJsonPath}'
              ' (downstream clients not converted; use “Convert”)',
        ),
      );
    }

    final deployPath = resourceDeployPathFor(resource, target);
    if (deployPath == null) {
      throw StateError(
        tr('${target.label} 不支持 ${resource.label} 覆盖', '${target.label} does not support applying ${resource.label}'),
      );
    }
    if (resource == AgentResourceKind.rule && target == SkillTarget.antigravity) {
      final written = await _applyRuleCacheToGeminiMd(cachePath, deployPath);
      return SkillSyncResult(
        ok: true,
        target: target,
        deployedFiles: written,
        message: written == 0
            ? tr(
                '缓存中无有效 Rule 文件，未修改 $deployPath',
                'No valid Rule file in cache; $deployPath unchanged',
              )
            : tr(
                '已将缓存 Rule 应用到正式 Antigravity 主源 → $deployPath（请按需点击「转换」分发全平台）',
                'Applied cached Rule to Antigravity → $deployPath (use “Convert” to distribute)',
              ),
      );
    }
    final cacheHasEntries = await _dirHasNonDotEntries(cachePath);
    final deployHasEntries = await _dirHasNonDotEntries(deployPath);
    if (!cacheHasEntries && deployHasEntries) {
      return SkillSyncResult(
        ok: true,
        target: target,
        deployedFiles: 0,
        message: tr(
          '缓存中无 ${target.label} ${resource.label} 文件，已跳过应用以免清空正式目录（请先下载或合并）',
          'No cached ${target.label} ${resource.label} files; skipped apply to avoid wiping the client folder (download or merge first)',
        ),
      );
    }
    final deploy = await _folderCopy.mirrorContents(
      sourceDir: cachePath,
      targetDir: deployPath,
    );
    final packages = resource == AgentResourceKind.skill
        ? await _folderCopy.countSkillPackages(deployPath)
        : 0;
    return SkillSyncResult(
      ok: true,
      target: target,
      deployedFiles: deploy.copiedFiles,
      packageCount: packages,
      message: tr(
        '已将缓存的 ${target.label} ${resource.label} 应用到正式目录：'
            '写入 ${deploy.copiedFiles} 个文件，删除多余 ${deploy.deletedEntries} 项'
            '${resource == AgentResourceKind.skill ? '（约 $packages 个 Skill 包）' : ''}'
            ' → $deployPath'
            '（未自动转换下游；请使用「转换」）',
        'Applied the cached ${target.label} ${resource.label}: '
            '${deploy.copiedFiles} files written, ${deploy.deletedEntries} extra items removed'
            '${resource == AgentResourceKind.skill ? ' (about $packages Skill packages)' : ''}'
            ' → $deployPath'
            ' (downstream clients not converted; use “Convert”)',
      ),
    );
  }

  Future<int> _applyRuleCacheToGeminiMd(
    String cachePath,
    String geminiMdPath,
  ) async {
    final cachedGemini = File(p.join(cachePath, 'GEMINI.md'));
    final destFile = File(geminiMdPath);
    if (await cachedGemini.exists()) {
      await ResilientFileOps.copyFileAtomic(cachedGemini, destFile);
      return 1;
    }
    final legacyRules = await CursorRuleMarkdown.loadGlobalRules(cachePath);
    if (legacyRules.isEmpty) return 0;
    final buf = StringBuffer();
    for (final r in legacyRules) {
      buf
        ..writeln('# ${r.heading}')
        ..writeln()
        ..writeln(r.body)
        ..writeln();
    }
    await ResilientFileOps.writeStringAtomic(
      destFile,
      '${buf.toString().trimRight()}\n',
    );
    return 1;
  }

  /// 直接从本机 Antigravity 正式目录上传到远端（缓存只用于下载暂存，不参与上传）。
  Future<SkillSyncResult> _doPushOne(
    AgentResourceKind resource,
    SkillTarget target,
  ) async {
    final config = await _loadConfig();
    if (!config.enabled || !config.isConfigured) {
      throw StateError(tr('请先配置并启用 WebDAV', 'Configure and enable WebDAV first'));
    }
    Directory? staging;
    late final String localDir;
    if (resource == AgentResourceKind.hook) {
      final layout = target == SkillTarget.antigravity
          ? CursorHooksLayout.antigravityUser()
          : CursorHooksLayout.cursorUser();
      if (layout == null) {
        throw StateError(
          tr('当前平台不支持 Hook 上传', 'Hook upload is not supported on this platform'),
        );
      }
      staging = await WritableTemp.createDir('mcp_hub_hooks_push');
      await _hooksBundle.exportFromLayout(
        layout: layout,
        bundleDir: staging.path,
      );
      localDir = staging.path;
    } else if (resource == AgentResourceKind.rule &&
        target == SkillTarget.antigravity) {
      final deployPath = resourceDeployPathFor(resource, target);
      if (deployPath == null) {
        throw StateError(
          tr('${target.label} 不支持 ${resource.label} 上传', '${target.label} does not support uploading ${resource.label}'),
        );
      }
      staging = await WritableTemp.createDir('mcp_hub_rules_push');
      final srcFile = File(deployPath);
      if (await srcFile.exists()) {
        await ResilientFileOps.copyFileAtomic(
          srcFile,
          File(p.join(staging.path, 'GEMINI.md')),
        );
      }
      localDir = staging.path;
    } else {
      final deployPath = resourceDeployPathFor(resource, target);
      if (deployPath == null) {
        throw StateError(
          tr('${target.label} 不支持 ${resource.label} 上传', '${target.label} does not support uploading ${resource.label}'),
        );
      }
      await Directory(deployPath).create(recursive: true);
      localDir = deployPath;
    }
    try {
      final client = _folderSync.clientFor(config);
      if (client == null) {
        throw StateError(tr('WebDAV 未配置完整', 'WebDAV is not fully configured'));
      }
      final remoteZip = _folderSync.remoteResourceZip(
        config,
        resource.wireName,
      );
      final pushedCount = await _folderSync.pushFolder(
        client: client,
        config: config,
        resourceWireName: resource.wireName,
        localDir: localDir,
        onProgress: (done, total) =>
            _reportProgress(tr('正在上传 ${resource.label}', 'Uploading ${resource.label}'), done, total),
        cancellationToken: _activeCancellationToken,
      );
      final skipped = _folderSync.consumePushSkipped(resource.wireName);
      final packages = resource == AgentResourceKind.skill
          ? await _folderCopy.countSkillPackages(localDir)
          : 0;
      if (skipped) {
        return SkillSyncResult(
          ok: true,
          target: target,
          pushedFiles: 0,
          packageCount: packages,
          recordAttempt: false,
          message: tr(
            '${resource.label} 无变动，已跳过上传（$pushedCount 个文件）',
            '${resource.label} unchanged; upload skipped ($pushedCount files)',
          ),
        );
      }
      final uploadedAt = DateTime.now().toUtc();
      await _rememberPackageUploadedAt(resource, uploadedAt);
      return SkillSyncResult(
        ok: true,
        target: target,
        pushedFiles: pushedCount,
        packageCount: packages,
        message: tr(
          '已从 ${target.label} 正式目录打包并上传 ${resource.label}：$pushedCount 个文件'
              '${resource == AgentResourceKind.skill ? '（约 $packages 个 Skill 包）' : ''}'
              '（版本 ${formatPackageTime(uploadedAt)}）'
              ' → $remoteZip（已覆盖同名压缩包）',
          'Packaged and uploaded ${resource.label} from the ${target.label} folder: $pushedCount files'
              '${resource == AgentResourceKind.skill ? ' (about $packages Skill packages)' : ''}'
              ' (version ${formatPackageTime(uploadedAt)})'
              ' → $remoteZip (same-name archive replaced)',
        ),
      );
    } finally {
      if (staging != null) {
        try {
          if (await staging.exists()) await staging.delete(recursive: true);
        } catch (_) {}
      }
    }
  }

  Future<SkillSyncResult> _forEachWebDavTarget({
    required AgentResourceKind? resource,
    required String activity,
    required String emptyMessage,
    required Future<SkillSyncResult> Function(
      AgentResourceKind resource,
      SkillTarget target,
    )
    each,
  }) async {
    return _run(
      resource,
      null,
      () async {
        final kinds = resource == null ? AgentResourceKind.values : [resource];
        final tasks = <({AgentResourceKind kind, SkillTarget target})>[
          for (final kind in kinds)
            for (final target in kind.webDavTargets)
              (kind: kind, target: target),
        ];
        if (tasks.isEmpty) {
          return SkillSyncResult(ok: true, message: emptyMessage);
        }

        final outcomes = List<({SkillSyncResult? result, Object? error})?>.filled(
          tasks.length,
          null,
        );
        var completed = 0;
        final queue = Queue<int>.from(List.generate(tasks.length, (i) => i));
        final workerCount = tasks.length < 3 ? tasks.length : 3;
        _reportProgress(activity, 0, tasks.length);

        Future<void> worker() async {
          while (queue.isNotEmpty) {
            if (_activeCancellationToken?.isCancelled ?? false) {
              return;
            }
            final index = queue.removeFirst();
            final task = tasks[index];
            try {
              final res = await each(task.kind, task.target);
              outcomes[index] = (result: res, error: null);
            } on SyncCancelledException {
              return;
            } catch (error) {
              outcomes[index] = (result: null, error: error);
            } finally {
              completed += 1;
              _reportProgress(
                '$activity ${task.kind.label}',
                completed,
                tasks.length,
              );
            }
          }
        }

        await Future.wait(List.generate(workerCount, (_) => worker()));
        _activeCancellationToken?.throwIfCancelled();

        var pulledFiles = 0;
        var pushedFiles = 0;
        var deployedFiles = 0;
        var packageCount = 0;
        final parts = <String>[];
        var allOk = true;

        for (var i = 0; i < tasks.length; i++) {
          final task = tasks[i];
          final outcome = outcomes[i]!;
          if (outcome.error != null) {
            final error = outcome.error!;
            allOk = false;
            parts.add(
              tr(
                '${task.kind.label}/${task.target.label}：失败（$error）',
                '${task.kind.label}/${task.target.label}: failed ($error)',
              ),
            );
            debugPrint('$activity ${task.kind.label} ${task.target.label} 失败: $error');
            _rememberResourceOutcome(task.kind, false, '$error');
            await recordResourceWebDavAttempt(
              store: _attemptStore,
              activity: activity,
              packageKey: task.kind.wireName,
              ok: false,
              recordAttempt: true,
            );
          } else {
            final one = outcome.result!;
            pulledFiles += one.pulledFiles;
            pushedFiles += one.pushedFiles;
            deployedFiles += one.deployedFiles;
            packageCount += one.packageCount;
            parts.add(one.message);
            if (!one.ok) allOk = false;
            _rememberResourceOutcome(task.kind, one.ok, one.message);
            await recordResourceWebDavAttempt(
              store: _attemptStore,
              activity: activity,
              packageKey: task.kind.wireName,
              ok: one.ok,
              recordAttempt: one.recordAttempt,
            );
          }
        }
        return SkillSyncResult(
          ok: allOk,
          pulledFiles: pulledFiles,
          pushedFiles: pushedFiles,
          deployedFiles: deployedFiles,
          packageCount: packageCount,
          message: parts.isEmpty ? emptyMessage : parts.join(tr('；', '; ')),
        );
      },
      activity: activity,
      persistAttempt: false,
    );
  }

  Future<SkillSyncResult> _run(
    AgentResourceKind? resource,
    SkillTarget? target,
    Future<SkillSyncResult> Function() action, {
    String? activity,
    bool persistAttempt = true,
  }) async {
    final effectiveActivity = activity ?? tr('同步', 'Sync');
    if (status == SkillSyncStatus.syncing) {
      return SkillSyncResult(
        ok: false,
        message: tr('已有配置传输正在进行中，请稍候', 'A configuration transfer is already in progress; please wait'),
      );
    }
    final token = SyncCancellationToken.current ?? SyncCancellationToken();
    _activeCancellationToken = token;
    status = SkillSyncStatus.syncing;
    lastTarget = target;
    lastResource = resource;
    lastError = null;
    progress = SyncProgress(
      label: '$effectiveActivity ${resource?.label ?? tr('文件夹资源', 'Folder resources')}',
      cancellationToken: token,
    );
    notifyListeners();
    final warnings = UploadSizeWarnings();
    try {
      token.throwIfCancelled();
      final raw = await warnings.run(() => action());
      final result = warnings.isEmpty ? raw : raw.withMessage(warnings.prependTo(raw.message));
      lastMessage = result.message;
      lastSyncedAt = DateTime.now();
      lastError = result.ok ? null : result.message;
      status = result.ok ? SkillSyncStatus.success : SkillSyncStatus.error;
      _rememberOutcome(resource, result.ok, result.message);
      if (persistAttempt && resource != null) {
        await recordResourceWebDavAttempt(
          store: _attemptStore,
          activity: effectiveActivity,
          packageKey: resource.wireName,
          ok: result.ok,
          recordAttempt: result.recordAttempt,
        );
      }
      return result;
    } on SyncCancelledException catch (error) {
      lastError = null;
      lastMessage = error.message;
      status = SkillSyncStatus.idle;
      return SkillSyncResult(ok: false, target: target, message: error.message);
    } catch (error) {
      lastError = warnings.prependTo('$error');
      lastMessage = lastError;
      status = SkillSyncStatus.error;
      _rememberOutcome(resource, false, lastError!);
      if (persistAttempt && resource != null) {
        await recordResourceWebDavAttempt(
          store: _attemptStore,
          activity: effectiveActivity,
          packageKey: resource.wireName,
          ok: false,
          recordAttempt: true,
        );
      }
      debugPrint('Skill 下载/上传失败: $error');
      return SkillSyncResult(ok: false, target: target, message: lastError!);
    } finally {
      _activeCancellationToken = null;
      progress = null;
      notifyListeners();
    }
  }

  String? failureFor(AgentResourceKind? resource) {
    if (resource == null) return bulkFailure;
    return resourceFailures[resource];
  }

  void _rememberOutcome(AgentResourceKind? resource, bool ok, String message) {
    if (resource == null) {
      bulkFailure = ok ? null : message;
      return;
    }
    _rememberResourceOutcome(resource, ok, message);
  }

  void _rememberResourceOutcome(
    AgentResourceKind resource,
    bool ok,
    String message,
  ) {
    if (ok) {
      resourceFailures.remove(resource);
    } else {
      resourceFailures[resource] = message;
    }
  }

  Future<void> _rememberPackageUploadedAt(
    AgentResourceKind resource,
    DateTime? time,
  ) async {
    if (time == null) return;
    packageUploadedAt[resource] = time;
    await _versionStore.save(resource.wireName, time);
  }

  void _reportProgress(String label, int done, int total) {
    progress = SyncProgress(
      label: label,
      current: done,
      total: total,
      cancellationToken: _activeCancellationToken,
    );
    final now = DateTime.now();
    if (done == 0 ||
        done == total ||
        _progressStamp == null ||
        now.difference(_progressStamp!) >= const Duration(milliseconds: 100)) {
      _progressStamp = now;
      notifyListeners();
    }
  }
}

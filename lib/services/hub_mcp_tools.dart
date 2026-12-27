import 'package:mcp_dart/mcp_dart.dart';

import '../common/agent_platforms.dart';
import '../controllers/hub_controller.dart';
import '../features/skill_sync/skill_sync.dart';
import '../models/mcp_transport.dart';
import 'hub_mcp_constants.dart';
import 'hub_mcp_results.dart';
import 'mcp_repo_post_pull.dart';
import 'repo_name.dart';

/// Register tools so Cursor/Codex can operate Agent Hub itself.
void registerHubMcpTools(McpServer server, HubController hub) {
  server.registerTool(
    'list_servers',
    description: '列出 Hub 管理的全部 MCP（含内置 hubMCP）',
    inputSchema: JsonSchema.object(properties: const {}),
    annotations: const ToolAnnotations(
      readOnlyHint: true,
      openWorldHint: false,
    ),
    callback: (args, extra) async {
      return mcpJsonResult({
        'hubEndpoint': hub.hubEndpointUrl,
        'hubStatus': hub.hubMcpHost.status.name,
        'servers': [
          for (final s in hub.servers)
            {
              'id': s.id,
              'name': s.name,
              'transport': s.transport.wireName,
              'enabled': s.enabled,
              'builtIn': s.builtIn,
              'repoUrl': s.repoUrl,
              'localPath': s.localPath,
              'command': s.command,
              'args': s.args,
              'envKeys': s.env.keys.toList(),
              'env': {for (final k in s.env.keys) k: '***'},
              'cwd': s.cwd,
              'url': s.url,
              'autoStart': s.autoStart,
              'runtime': hub.runtimeInfoFor(s).toJson(),
            },
        ],
      });
    },
  );

  server.registerTool(
    'add_server',
    description:
        '添加一个 MCP（仅注册，默认禁用且不自动拉起/构建）：可传 Git URL（https://、ssh:// 或 git@host:path，名称可省略，自动取仓库名），'
        'stdio 填 command/args/env/cwd，HTTP 填 url',
    inputSchema: JsonSchema.object(
      properties: {
        'repoUrl': JsonSchema.string(
          description: 'Git 仓库 URL（仅允许 https://、ssh:// 或 git@host:path）',
        ),
        'name': JsonSchema.string(description: '可选；默认取 URL 仓库名'),
        'transport': JsonSchema.string(description: 'stdio 或 http，默认 stdio'),
        'command': JsonSchema.string(),
        'args': JsonSchema.array(items: JsonSchema.string()),
        'env': JsonSchema.object(
          description: '环境变量（仅存本机，不进 WebDAV）',
          additionalProperties: JsonSchema.string(),
        ),
        'cwd': JsonSchema.string(description: 'stdio 工作目录（本机路径）'),
        'url': JsonSchema.string(description: 'HTTP 端点'),
        'enabled': JsonSchema.boolean(
          description: '经 MCP 添加时出于安全考虑强制为 false（需在 Hub UI 启用）',
        ),
        'cloneRepo': JsonSchema.boolean(description: '是否 git clone，默认 true'),
        'autoStart': JsonSchema.boolean(
          description: '经 MCP 添加时出于安全考虑强制为 false（不会自动拉起进程）',
        ),
      },
    ),
    annotations: const ToolAnnotations(
      readOnlyHint: false,
      destructiveHint: false,
      openWorldHint: true,
    ),
    callback: (args, extra) async {
      try {
        final transportRaw =
            mcpTrimmedString(args['transport'])?.toLowerCase() ?? 'stdio';
        final McpTransport transport;
        if (transportRaw == 'stdio') {
          transport = McpTransport.stdio;
        } else if (transportRaw == 'http') {
          transport = McpTransport.http;
        } else {
          return mcpErrorResult(
            '未知 transport：$transportRaw（仅支持 stdio | http）',
          );
        }

        final rawRepoUrl = mcpTrimmedString(args['repoUrl']);
        final String? validatedRepoUrl = rawRepoUrl == null
            ? null
            : RepoUrlValidator.validate(rawRepoUrl);

        final enabledExplicit = args.containsKey('enabled');
        final parsedEnabled = enabledExplicit
            ? mcpStrictBool(args['enabled'])
            : false;
        if (enabledExplicit && parsedEnabled == null) {
          return mcpErrorResult('enabled 参数必须为布尔值');
        }
        final cloneRepo = args.containsKey('cloneRepo')
            ? mcpStrictBool(args['cloneRepo'])
            : true;
        if (cloneRepo == null) {
          return mcpErrorResult('cloneRepo 参数必须为布尔值');
        }
        final autoStartExplicit = args.containsKey('autoStart');
        final parsedAutoStart = autoStartExplicit
            ? mcpStrictBool(args['autoStart'])
            : false;
        if (autoStartExplicit && parsedAutoStart == null) {
          return mcpErrorResult('autoStart 参数必须为布尔值');
        }

        final rawName = mcpTrimmedString(args['name']) ?? '';
        final fromUrl = RepoName.fromGitUrl(validatedRepoUrl);
        final resolvedName = rawName.isNotEmpty ? rawName : (fromUrl ?? '');
        final candidateId = RepoName.slug(
          resolvedName.isNotEmpty ? resolvedName : (fromUrl ?? ''),
        );
        if (rawName.toLowerCase() == HubMcpConstants.serverKey.toLowerCase() ||
            candidateId.toLowerCase() ==
                HubMcpConstants.serverKey.toLowerCase()) {
          return mcpErrorResult(
            '不可使用保留名称：${HubMcpConstants.serverKey}',
          );
        }
        final duplicateExists =
            (rawName.isNotEmpty && hub.serverById(rawName) != null) ||
            (candidateId.isNotEmpty &&
                (hub.serverById(candidateId) != null ||
                    hub.servers.any(
                      (s) => s.id.toLowerCase() == candidateId.toLowerCase(),
                    )));
        if (duplicateExists) {
          return mcpErrorResult(
            '已存在同名 MCP：${candidateId.isNotEmpty ? candidateId : rawName}',
          );
        }

        // Security invariant: MCP callers cannot immediately spawn processes or
        // execute npm/uv build scripts via add_server.
        final id = await McpRepoPostPull.withoutAutoBuild(
          () => hub.addServer(
            name: rawName,
            transport: transport,
            repoUrl: validatedRepoUrl,
            command: mcpTrimmedString(args['command']),
            args: mcpStringList(args['args']),
            env: mcpStringMap(args['env']),
            cwd: mcpTrimmedString(args['cwd']),
            url: mcpTrimmedString(args['url']),
            enabled: false,
            autoStart: false,
            cloneRepo: cloneRepo,
          ),
        );
        return mcpJsonResult({
          'ok': true,
          'id': id,
          'enabled': false,
          'autoStart': false,
          'message': hub.lastMessage,
        });
      } catch (error) {
        return mcpErrorResult('$error');
      }
    },
  );

  server.registerTool(
    'set_enabled',
    description:
        '启用或禁用某个 MCP：同步 Hub 进程，并立即写入已登记的客户端配置（Antigravity / Cursor / Codex / OpenCode）',
    inputSchema: JsonSchema.object(
      properties: {'id': JsonSchema.string(), 'enabled': JsonSchema.boolean()},
      required: ['id', 'enabled'],
    ),
    annotations: const ToolAnnotations(
      readOnlyHint: false,
      destructiveHint: false,
      openWorldHint: false,
    ),
    callback: (args, extra) async {
      final id = mcpTrimmedString(args['id']);
      if (id == null) return mcpErrorResult('id 不能为空');
      if (hub.serverById(id) == null) {
        return mcpErrorResult('未找到 MCP：$id');
      }
      try {
        final enabled = mcpStrictBool(args['enabled']);
        if (enabled == null) {
          return mcpErrorResult('enabled 参数必须为布尔值');
        }
        await hub.setEnabled(id, enabled);
        return mcpJsonResult({
          'ok': hub.lastSetEnabledOk,
          'id': id,
          'enabled': enabled,
          'message': hub.lastMessage,
        });
      } catch (error) {
        return mcpErrorResult('$error');
      }
    },
  );

  server.registerTool(
    'update_server',
    description: '对指定 MCP 本地仓库执行 git pull，并按项目类型自动 npm 构建 / uv sync',
    inputSchema: JsonSchema.object(
      properties: {'id': JsonSchema.string()},
      required: ['id'],
    ),
    annotations: const ToolAnnotations(
      readOnlyHint: false,
      destructiveHint: false,
      openWorldHint: true,
    ),
    callback: (args, extra) async {
      final id = mcpTrimmedString(args['id']);
      if (id == null) return mcpErrorResult('id 不能为空');
      try {
        await hub.updateServer(id);
        return mcpJsonResult({'ok': true, 'message': hub.lastMessage});
      } catch (error) {
        return mcpErrorResult('$error');
      }
    },
  );

  server.registerTool(
    'update_all_servers',
    description: '对所有可 Git 更新的 MCP 执行 pull，并自动构建 / 同步依赖',
    inputSchema: JsonSchema.object(properties: const {}),
    annotations: const ToolAnnotations(
      readOnlyHint: false,
      destructiveHint: false,
      openWorldHint: true,
    ),
    callback: (args, extra) async {
      try {
        await hub.updateAllServers();
        return mcpJsonResult({
          'ok': hub.lastUpdateAllOk,
          'message': hub.lastMessage,
        });
      } catch (error) {
        return mcpErrorResult('$error');
      }
    },
  );

  server.registerTool(
    'remove_server',
    description: '从 Hub 移除 MCP 条目并删除本地 clone（不能移除内置 hubMCP）',
    inputSchema: JsonSchema.object(
      properties: {'id': JsonSchema.string()},
      required: ['id'],
    ),
    annotations: const ToolAnnotations(
      readOnlyHint: false,
      destructiveHint: true,
      openWorldHint: false,
    ),
    callback: (args, extra) async {
      final id = mcpTrimmedString(args['id']);
      if (id == null) return mcpErrorResult('id 不能为空');
      if (id == HubMcpConstants.serverKey) {
        return mcpErrorResult('不能移除内置 hubMCP');
      }
      if (hub.serverById(id) == null) {
        return mcpErrorResult('未找到 MCP：$id');
      }
      try {
        await hub.removeServer(id);
        return mcpJsonResult({'ok': true, 'id': id});
      } catch (error) {
        return mcpErrorResult('$error');
      }
    },
  );

  server.registerTool(
    'configure_clients',
    description:
        '一键把全部 MCP 写入已登记的客户端（Antigravity / Cursor / Codex / OpenCode）。'
        '会从各客户端移除 Hub 已删除的 MCP；导入未登记 MCP 请使用 import_from_clients。',
    inputSchema: JsonSchema.object(
      properties: {
        'target': JsonSchema.string(
          description:
              'all | antigravity | cursor | codex | openCode | opencode，默认 all',
        ),
      },
    ),
    annotations: const ToolAnnotations(
      readOnlyHint: false,
      destructiveHint: false,
      openWorldHint: false,
    ),
    callback: (args, extra) async {
      final target = mcpTrimmedString(args['target'])?.toLowerCase() ?? 'all';
      try {
        if (target == 'all') {
          final r = await hub.configureAllClients();
          return mcpJsonResult({'ok': r.ok, 'message': r.message});
        }
        final platform = AgentPlatformDefinition.tryParse(target);
        if (platform == null) {
          return mcpErrorResult('未知 target：$target');
        }
        final definition = AgentPlatforms.of(platform);
        if (!definition.supportsMcpConfigure) {
          return mcpErrorResult('${definition.label} 暂不支持 MCP 配置写入');
        }
        final r = await hub.configureClient(platform);
        return mcpJsonResult({
          'ok': r.ok,
          'message': r.message,
          'path': r.path,
        });
      } catch (error) {
        return mcpErrorResult('$error');
      }
    },
  );

  server.registerTool(
    'import_from_clients',
    description:
        '从 Antigravity / Cursor / Codex / OpenCode 配置文件导入 Hub 未登记的 MCP（不覆盖已有条目）',
    inputSchema: JsonSchema.object(properties: const {}),
    annotations: const ToolAnnotations(
      readOnlyHint: false,
      destructiveHint: false,
      openWorldHint: false,
    ),
    callback: (args, extra) async {
      try {
        final r = await hub.importMissingFromClients();
        return mcpJsonResult({
          'ok': r.ok,
          'message': r.message,
          'imported': r.imported.map((s) => s.id).toList(),
          'skippedIds': r.skippedIds,
        });
      } catch (error) {
        return mcpErrorResult('$error');
      }
    },
  );

  server.registerTool(
    'get_hub_status',
    description: '查看内置 hubMCP 服务状态与端点',
    inputSchema: JsonSchema.object(properties: const {}),
    annotations: const ToolAnnotations(
      readOnlyHint: true,
      openWorldHint: false,
    ),
    callback: (args, extra) async {
      final host = hub.hubMcpHost;
      return mcpJsonResult({
        'id': HubMcpConstants.serverKey,
        'supported': host.isSupported,
        'status': host.status.name,
        'endpoint': hub.hubEndpointUrl,
        'port': host.boundPort,
        'lastError': host.lastError,
        'lastAttempts': hub.syncAttempts.toStatusJson(),
        'webdav': {
          'enabled': hub.webDavConfig.enabled,
          'status': hub.webDavSync.status.name,
          'lastError': hub.webDavSync.lastError,
          'lastSyncedAt': hub.webDavSync.lastSyncedAt?.toIso8601String(),
          'catalogUploadedAt': hub.webDavSync.catalogUploadedAt
              ?.toIso8601String(),
        },
      });
    },
  );

  server.registerTool(
    'sync_webdav',
    description: '立即把 MCP 清单与远端 catalog.zip 三路合并，再覆盖上传压缩包（需已配置）',
    inputSchema: JsonSchema.object(properties: const {}),
    annotations: const ToolAnnotations(
      readOnlyHint: false,
      destructiveHint: false,
      openWorldHint: true,
    ),
    callback: (args, extra) async {
      try {
        await hub.syncWebDavNow();
        return mcpJsonResult({
          'ok': hub.webDavSync.status.name != 'error',
          'status': hub.webDavSync.status.name,
          'message': hub.lastMessage,
          'lastError': hub.webDavSync.lastError,
        });
      } catch (error) {
        return mcpErrorResult('$error');
      }
    },
  );

  server.registerTool(
    'sync_skills',
    description:
        'WebDAV 仅下载/上传 Antigravity 主源 Skill（固定名 skills.zip 覆盖）。'
        'direction=pull：远端压缩包解压覆盖到本机缓存（不覆盖正式目录）；'
        'direction=merge：远端压缩包解压后合并到缓存（覆盖同名，不删多余项）；'
        'direction=apply：缓存全量镜像到正式 Antigravity 目录（缓存为空且正式目录非空时跳过防误删）；'
        'direction=push：本机 Antigravity 正式目录打包为 skills.zip 覆盖远端（不经缓存）。'
        'target=cursor、codex 或 openCode 时仅执行本机 Antigravity→目标客户端转换（不访问 WebDAV）。',
    inputSchema: JsonSchema.object(
      properties: {
        'target': JsonSchema.string(
          description:
              'all | antigravity | cursor | codex | openCode | opencode，默认 all',
        ),
        'direction': JsonSchema.string(
          description: 'pull（默认）| merge | apply | push',
        ),
      },
    ),
    annotations: const ToolAnnotations(
      readOnlyHint: false,
      destructiveHint: false,
      openWorldHint: true,
    ),
    callback: (args, extra) =>
        _handleResourceSync(hub, AgentResourceKind.skill, args),
  );

  server.registerTool(
    'sync_hooks',
    description:
        'WebDAV 仅下载/上传 Antigravity 主源 Hook（固定名 hooks.zip，含 hooks.json 与 hooks/）。'
        'direction=pull：远端压缩包解压覆盖到本机缓存（不覆盖正式目录）；'
        'direction=merge：远端压缩包解压后合并到缓存（覆盖同名，不删多余项）；'
        'direction=apply：缓存写入正式 Antigravity hooks.json 与 hooks/（缓存为空且正式目录非空时跳过防误删）；'
        'direction=push：本机 Antigravity 正式 Hook 打包为 hooks.zip 覆盖远端（不经缓存）。'
        'target=cursor 或 codex 时仅执行本机 Antigravity→目标客户端转换（不访问 WebDAV）。',
    inputSchema: JsonSchema.object(
      properties: {
        'target': JsonSchema.string(
          description: 'all | antigravity | cursor | codex，默认 all',
        ),
        'direction': JsonSchema.string(
          description: 'pull（默认）| merge | apply | push',
        ),
      },
    ),
    annotations: const ToolAnnotations(
      readOnlyHint: false,
      destructiveHint: false,
      openWorldHint: true,
    ),
    callback: (args, extra) =>
        _handleResourceSync(hub, AgentResourceKind.hook, args),
  );
}

Future<CallToolResult> _handleResourceSync(
  HubController hub,
  AgentResourceKind resource,
  Map<String, dynamic> args,
) async {
  final targetRaw = mcpTrimmedString(args['target'])?.toLowerCase() ?? 'all';
  final direction =
      mcpTrimmedString(args['direction'])?.toLowerCase() ?? 'pull';
  const allowedDirections = {'pull', 'merge', 'apply', 'push'};
  if (!allowedDirections.contains(direction)) {
    return mcpErrorResult(
      '未知 direction：$direction（仅支持 pull | merge | apply | push）',
    );
  }

  Map<String, Object?> pack(SkillSyncResult r) => {
    'ok': r.ok,
    'message': r.message,
    'pulledFiles': r.pulledFiles,
    'pushedFiles': r.pushedFiles,
    'deployedFiles': r.deployedFiles,
    'packageCount': r.packageCount,
  };

  try {
    if (targetRaw == 'all' || targetRaw == 'antigravity') {
      final SkillSyncResult r;
      switch (direction) {
        case 'push':
          r = resource == AgentResourceKind.skill
              ? await hub.pushAllSkillsToWebDav()
              : await hub.pushResourceToAllTargets(resource);
        case 'apply':
          r = await hub.applyResourceFromCache(resource);
        case 'merge':
          r = await hub.mergeResourceToAllTargets(resource);
        default:
          r = resource == AgentResourceKind.skill
              ? await hub.syncAllSkillsFromWebDav()
              : await hub.syncResourceToAllTargets(resource);
      }
      return mcpJsonResult(pack(r));
    }

    final platform = AgentPlatformDefinition.tryParse(targetRaw);
    if (platform == null) {
      return mcpErrorResult('未知 target：$targetRaw');
    }
    if (!resource.canConvertTo(platform)) {
      return mcpErrorResult(
        '${platform.label} 暂不支持 ${resource.label} 转换或同步',
      );
    }
    if (direction == 'push') {
      return mcpJsonResult({
        'ok': false,
        'message':
            '远端仅保留 Antigravity 主源；${platform.label} 不上传 WebDAV，请使用 target=antigravity 或 all 上传，或在本机执行转换',
      });
    }
    if (direction != 'pull') {
      return mcpErrorResult(
        '${platform.label} 仅支持本机转换（direction=pull）；请对 target=antigravity 或 all 使用 $direction',
      );
    }
    final r = await hub.convertResourceFromCursor(resource, target: platform);
    return mcpJsonResult(pack(r));
  } catch (error) {
    return mcpErrorResult('$error');
  }
}

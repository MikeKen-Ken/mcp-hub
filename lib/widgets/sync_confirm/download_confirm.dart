import 'package:flutter/material.dart';

import '../../common/app_locale.dart';
import '../../common/package_time.dart';

class RemotePackageDateQuery {
  const RemotePackageDateQuery({required this.label, required this.load});

  final String label;
  final Future<DateTime?> Function() load;
}

/// 下载覆盖前确认，并展示远端压缩包日期。
Future<bool> confirmRemoteDownload(
  BuildContext context, {
  required String title,
  required String body,
  required List<RemotePackageDateQuery> packages,
}) async {
  return await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: Text(title),
          content: _DownloadConfirmBody(body: body, packages: packages),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: Text(tr('取消', 'Cancel')),
            ),
            FilledButton(
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: Text(tr('确认下载', 'Confirm download')),
            ),
          ],
        ),
      ) ??
      false;
}

Future<bool> confirmCatalogReplace(
  BuildContext context, {
  required Future<DateTime?> Function() loadRemoteUploadedAt,
}) {
  return confirmRemoteDownload(
    context,
    title: tr('确认替换本地 MCP 清单？', 'Replace the local Catalog?'),
    body: tr(
      '这会下载远端 MCP 清单并立即替换 Hub 列表。\n\n'
          '本地多余的条目会被移除；本地路径、密钥和启用状态会保留。\n\n'
          '若想保留两边新增条目请使用「合并」。此操作不会修改客户端 MCP 配置。',
      'This will download the remote Catalog and replace the Hub list now.\n\n'
          'Extra local entries will be removed; paths, secrets, and enabled states remain local.\n\n'
          'Use Merge if you want to keep entries from both sides. Client MCP config does not change.',
    ),
    packages: [
      RemotePackageDateQuery(
        label: tr('MCP 清单', 'Catalog'),
        load: loadRemoteUploadedAt,
      ),
    ],
  );
}

Future<bool> confirmHubConfigurationDownload(
  BuildContext context, {
  required Future<DateTime?> Function() loadCatalogUploadedAt,
  required List<RemotePackageDateQuery> folderPackages,
}) {
  return confirmRemoteDownload(
    context,
    title: tr('确认下载 Hub 配置？', 'Download Hub configuration?'),
    body: tr(
      '只从可信的 WebDAV 下载。将替换 MCP 清单、缓存，恢复服务开关、自启和 Hub 偏好。环境变量只接收名称，保留本机值。\n\n已安装客户端的同名资源和 Codex 插件会直接更新，可能包含可执行代码。按源机设置启用或关闭 Hub 创建的托盘登录启动，其他启动项保留。不会自动授予 Node 权限。Antigravity 缓存仍需手动应用。',
      'Use trusted WebDAV only. Replaces the catalog and cache, restores service flags, startup and Hub preferences. Environment values stay local. Installed client files and Codex plugin code are updated directly. Hub-managed tray startup follows the source. Other startup entries are kept. No Node grants. Apply Antigravity cache separately.',
    ),
    packages: [
      RemotePackageDateQuery(
        label: tr('MCP 清单', 'Catalog'),
        load: loadCatalogUploadedAt,
      ),
      ...folderPackages,
    ],
  );
}

class _DownloadConfirmBody extends StatefulWidget {
  const _DownloadConfirmBody({required this.body, required this.packages});

  final String body;
  final List<RemotePackageDateQuery> packages;

  @override
  State<_DownloadConfirmBody> createState() => _DownloadConfirmBodyState();
}

class _DownloadConfirmBodyState extends State<_DownloadConfirmBody> {
  late final List<Future<DateTime?>> _futures;

  @override
  void initState() {
    super.initState();
    _futures = [for (final package in widget.packages) package.load()];
  }

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: 420,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(widget.body),
          const SizedBox(height: 16),
          for (var i = 0; i < widget.packages.length; i++)
            _RemoteDateLine(
              label: widget.packages[i].label,
              future: _futures[i],
            ),
        ],
      ),
    );
  }
}

class _RemoteDateLine extends StatelessWidget {
  const _RemoteDateLine({required this.label, required this.future});

  final String label;
  final Future<DateTime?> future;

  @override
  Widget build(BuildContext context) {
    final style = Theme.of(context).textTheme.bodyMedium;
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: FutureBuilder<DateTime?>(
        future: future,
        builder: (context, snapshot) {
          if (snapshot.connectionState != ConnectionState.done) {
            return Text(
              tr('$label：正在读取远端日期…', '$label: Reading remote date…'),
              style: style,
            );
          }
          if (snapshot.hasError) {
            return Text(
              tr('$label：无法读取远端日期', '$label: Could not read remote date'),
              style: style,
            );
          }
          final time = snapshot.data;
          if (time == null) {
            return Text(
              tr(
                '$label：暂无远端压缩包或日期信息',
                '$label: No remote package or date available',
              ),
              style: style,
            );
          }
          return Text(
            tr(
              '$label：远端版本 ${formatPackageTime(time)}',
              '$label: remote version ${formatPackageTime(time)}',
            ),
            style: style,
          );
        },
      ),
    );
  }
}

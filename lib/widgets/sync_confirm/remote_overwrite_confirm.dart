import 'package:flutter/material.dart';

import '../../common/app_locale.dart';

/// 手动上传前确认：远端同名压缩包会被本机内容整包覆盖。
Future<bool> confirmRemoteOverwrite(
  BuildContext context, {
  required String scope,
  Future<String?> Function()? loadWarningBanner,
  VoidCallback? onInspectChanges,
}) async {
  return await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: Text(tr('确认覆盖远端压缩包？', 'Replace remote package?')),
          content: _RemoteOverwriteBody(
            scope: scope,
            loadWarningBanner: loadWarningBanner,
          ),
          actions: [
            if (onInspectChanges != null)
              TextButton.icon(
                onPressed: () {
                  Navigator.of(dialogContext).pop(false);
                  onInspectChanges();
                },
                icon: const Icon(Icons.difference_outlined, size: 16),
                label: Text(tr('查看详细变更', 'Inspect changes')),
              ),
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: Text(tr('取消', 'Cancel')),
            ),
            FilledButton(
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: Text(tr('确认上传', 'Confirm upload')),
            ),
          ],
        ),
      ) ??
      false;
}

class _RemoteOverwriteBody extends StatefulWidget {
  const _RemoteOverwriteBody({
    required this.scope,
    this.loadWarningBanner,
  });

  final String scope;
  final Future<String?> Function()? loadWarningBanner;

  @override
  State<_RemoteOverwriteBody> createState() => _RemoteOverwriteBodyState();
}

class _RemoteOverwriteBodyState extends State<_RemoteOverwriteBody> {
  Future<String?>? _warningFuture;

  @override
  void initState() {
    super.initState();
    final loader = widget.loadWarningBanner;
    if (loader != null) {
      _warningFuture = loader().catchError((_) => null);
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          tr(
            '这会打包本地「${widget.scope}」并上传到 WebDAV。\n\n'
                '远端同名压缩包将被完全替换，其他设备尚未同步的内容可能会丢失。',
            'This will package the local "${widget.scope}" and upload it to WebDAV.\n\n'
                'The remote archive with the same name will be completely replaced. Unsynced content from other devices will be lost.',
          ),
        ),
        if (_warningFuture != null)
          FutureBuilder<String?>(
            future: _warningFuture,
            builder: (context, snapshot) {
              final warning = snapshot.data;
              if (warning == null || warning.trim().isEmpty) {
                return const SizedBox.shrink();
              }
              return Padding(
                padding: const EdgeInsets.only(top: 12),
                child: Container(
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: scheme.errorContainer.withValues(alpha: 0.45),
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(
                      color: scheme.error.withValues(alpha: 0.5),
                    ),
                  ),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Icon(
                        Icons.warning_amber_rounded,
                        size: 18,
                        color: scheme.error,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          warning,
                          style: TextStyle(
                            fontSize: 12,
                            color: scheme.onErrorContainer,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              );
            },
          ),
      ],
    );
  }
}

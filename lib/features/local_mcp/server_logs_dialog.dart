import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../common/app_locale.dart';
import '../../common/app_theme.dart';
import '../../controllers/hub_controller.dart';
import '../../widgets/hub_notice/hub_notice.dart';

Future<void> showServerLogsDialog(
  BuildContext context, {
  required HubController hub,
  required String serverId,
  required String serverName,
  String? initialError,
}) {
  return showDialog<void>(
    context: context,
    builder: (dialogContext) => ServerLogsDialog(
      hub: hub,
      serverId: serverId,
      serverName: serverName,
      initialError: initialError,
    ),
  );
}

class ServerLogsDialog extends StatefulWidget {
  const ServerLogsDialog({
    super.key,
    required this.hub,
    required this.serverId,
    required this.serverName,
    this.initialError,
  });

  final HubController hub;
  final String serverId;
  final String serverName;
  final String? initialError;

  @override
  State<ServerLogsDialog> createState() => _ServerLogsDialogState();
}

class _ServerLogsDialogState extends State<ServerLogsDialog> {
  final ScrollController _scrollController = ScrollController();

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  Future<void> _copyLogs(List<String> lines, String? lastError) async {
    final text = lines.isNotEmpty
        ? lines.join('\n')
        : (lastError ?? '');
    if (text.isEmpty) return;
    await Clipboard.setData(ClipboardData(text: text));
    if (!mounted) return;
    showHubNotice(
      context,
      message: tr('已复制输出日志', 'Copied process output'),
      ok: true,
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final semantic = AppSemanticColors.of(context);

    return ListenableBuilder(
      listenable: widget.hub,
      builder: (context, _) {
        final server = widget.hub.serverById(widget.serverId);
        final runtime = server == null
            ? null
            : widget.hub.runtimeInfoFor(server);
        final lastError = runtime?.lastError ?? widget.initialError;
        final lines = widget.hub.processOutputFor(widget.serverId);
        final hasCopyable =
            lines.isNotEmpty || (lastError != null && lastError.isNotEmpty);

        return AlertDialog(
          title: Row(
            children: [
              const Icon(Icons.article_outlined, size: 20),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  tr(
                    '${widget.serverName} · 输出日志',
                    '${widget.serverName} · Output Logs',
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              Text(
                tr('${lines.length} 行', '${lines.length} lines'),
                style: AppTypography.tabularFigures(
                  theme.textTheme.labelSmall!,
                ),
              ),
            ],
          ),
          content: ConstrainedBox(
            constraints: const BoxConstraints(
              minWidth: 320,
              maxWidth: 740,
              maxHeight: 460,
            ),
            child: SizedBox(
              width: 680,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (lastError != null && lastError.isNotEmpty) ...[
                    Container(
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(
                        color: scheme.errorContainer.withValues(alpha: 0.45),
                        borderRadius: BorderRadius.circular(AppRadius.md),
                        border: Border.all(
                          color: scheme.error.withValues(alpha: 0.35),
                        ),
                      ),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Icon(
                            Icons.error_outline,
                            size: 16,
                            color: scheme.error,
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: SelectableText(
                              lastError,
                              style: theme.textTheme.bodySmall?.copyWith(
                                color: scheme.onErrorContainer,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 10),
                  ],
                  Flexible(
                    child: Container(
                      width: double.infinity,
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        color: semantic.subtleBg,
                        borderRadius: BorderRadius.circular(AppRadius.md),
                        border: Border.all(color: semantic.hairline),
                      ),
                      child: lines.isEmpty
                          ? Center(
                              child: Padding(
                                padding: const EdgeInsets.symmetric(
                                  vertical: 24,
                                ),
                                child: Text(
                                  tr(
                                    '暂无捕获到进程输出（仅保留最近 200 行 stdout / stderr）',
                                    'No process output captured yet (keeps latest 200 stdout/stderr lines)',
                                  ),
                                  style: theme.textTheme.bodySmall,
                                ),
                              ),
                            )
                          : Scrollbar(
                              controller: _scrollController,
                              thumbVisibility: true,
                              child: SingleChildScrollView(
                                controller: _scrollController,
                                child: SelectableText.rich(
                                  TextSpan(
                                    style: AppTypography.monoOf(
                                      context,
                                      fontSize: 12,
                                      height: 1.45,
                                      color: scheme.onSurface,
                                    ),
                                    children: [
                                      for (var i = 0; i < lines.length; i++)
                                        TextSpan(
                                          text: i == lines.length - 1
                                              ? lines[i]
                                              : '${lines[i]}\n',
                                          style: lines[i].startsWith('[stderr]')
                                              ? TextStyle(color: scheme.error)
                                              : null,
                                        ),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                    ),
                  ),
                ],
              ),
            ),
          ),
          actions: [
            if (hasCopyable)
              TextButton.icon(
                onPressed: () => _copyLogs(lines, lastError),
                icon: const Icon(Icons.copy_outlined, size: 16),
                label: Text(tr('复制日志', 'Copy logs')),
              ),
            FilledButton(
              onPressed: () => Navigator.of(context).pop(),
              child: Text(tr('关闭', 'Close')),
            ),
          ],
        );
      },
    );
  }
}

import 'package:flutter/material.dart';

import '../../common/app_locale.dart';
import '../../common/app_theme.dart';
import '../../controllers/hub_controller.dart';
import '../../models/mcp_server_entry.dart';
import '../../models/mcp_transport.dart';
import '../../widgets/hub_notice/hub_notice.dart';

Future<void> showEditServerDialog(
  BuildContext context, {
  required HubController hub,
  required McpServerEntry server,
}) {
  return showDialog<void>(
    context: context,
    builder: (dialogContext) => EditServerDialog(hub: hub, server: server),
  );
}

class EditServerDialog extends StatefulWidget {
  const EditServerDialog({
    super.key,
    required this.hub,
    required this.server,
  });

  final HubController hub;
  final McpServerEntry server;

  @override
  State<EditServerDialog> createState() => _EditServerDialogState();
}

class _EnvRowModel {
  _EnvRowModel({String key = '', String value = '', this.obscure = true})
    : keyController = TextEditingController(text: key),
      valueController = TextEditingController(text: value);

  final TextEditingController keyController;
  final TextEditingController valueController;
  bool obscure;

  void dispose() {
    keyController.dispose();
    valueController.dispose();
  }
}

class _EditServerDialogState extends State<EditServerDialog> {
  late final TextEditingController _nameController;
  late final TextEditingController _commandController;
  late final TextEditingController _argsController;
  late final TextEditingController _cwdController;
  late final TextEditingController _urlController;
  late final TextEditingController _notesController;
  late McpTransport _transport;
  late final List<_EnvRowModel> _envRows;

  bool _busy = false;
  String? _validationError;

  @override
  void initState() {
    super.initState();
    final s = widget.server;
    _transport = s.transport;
    _nameController = TextEditingController(text: s.name);
    _commandController = TextEditingController(text: s.command ?? '');
    final hasSpaceInArgs = s.args.any((a) => a.contains(RegExp(r'\s')));
    _argsController = TextEditingController(
      text: s.args.join(hasSpaceInArgs ? '\n' : ' '),
    );
    _cwdController = TextEditingController(text: s.cwd ?? '');
    _urlController = TextEditingController(text: s.url ?? '');
    _notesController = TextEditingController(text: s.notes ?? '');

    _envRows = [
      for (final entry in s.env.entries)
        _EnvRowModel(key: entry.key, value: entry.value, obscure: true),
      for (final name in s.envNames)
        if (!s.env.containsKey(name))
          _EnvRowModel(key: name, value: '', obscure: true),
    ];
  }

  @override
  void dispose() {
    _nameController.dispose();
    _commandController.dispose();
    _argsController.dispose();
    _cwdController.dispose();
    _urlController.dispose();
    _notesController.dispose();
    for (final row in _envRows) {
      row.dispose();
    }
    super.dispose();
  }

  List<String> _parseArgs(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return const [];
    if (trimmed.contains('\n')) {
      return trimmed
          .split('\n')
          .map((e) => e.trim())
          .where((e) => e.isNotEmpty)
          .toList(growable: false);
    }
    return trimmed
        .split(RegExp(r'\s+'))
        .where((e) => e.isNotEmpty)
        .toList(growable: false);
  }

  void _addEnvRow() {
    setState(() {
      _envRows.add(_EnvRowModel(obscure: true));
      _validationError = null;
    });
  }

  void _removeEnvRow(int index) {
    setState(() {
      final removed = _envRows.removeAt(index);
      removed.dispose();
      _validationError = null;
    });
  }

  Future<void> _submit() async {
    final nextEnv = <String, String>{};
    final nextEnvNames = <String>[];
    final seenKeys = <String>{};

    for (final row in _envRows) {
      final key = row.keyController.text.trim();
      final value = row.valueController.text;
      if (key.isEmpty) {
        if (value.isNotEmpty) {
          setState(() {
            _validationError = tr(
              '存在已填写值但未填变量名的环境变量行',
              'An environment variable row has a value without a key',
            );
          });
          return;
        }
        continue;
      }
      if (!seenKeys.add(key)) {
        setState(() {
          _validationError = tr(
            '环境变量名重复：$key',
            'Duplicate environment variable key: $key',
          );
        });
        return;
      }
      if (value.isNotEmpty) {
        nextEnv[key] = value;
      } else {
        nextEnvNames.add(key);
      }
    }

    setState(() {
      _busy = true;
      _validationError = null;
    });

    final updated = widget.server.copyWith(
      name: _nameController.text.trim().isEmpty
          ? widget.server.name
          : _nameController.text.trim(),
      transport: _transport,
      command: _commandController.text.trim(),
      args: _parseArgs(_argsController.text),
      cwd: _cwdController.text.trim(),
      clearCwd: _cwdController.text.trim().isEmpty,
      url: _urlController.text.trim(),
      notes: _notesController.text.trim(),
      env: nextEnv,
      envNames: nextEnvNames,
      touch: true,
    );

    try {
      await widget.hub.editServer(updated);
      if (!mounted) return;
      Navigator.of(context).pop();
      showHubNotice(
        context,
        message: tr('已保存 ${updated.name} 的配置', 'Saved ${updated.name}'),
        ok: true,
      );
    } catch (error) {
      if (!mounted) return;
      setState(() => _busy = false);
      showHubNotice(context, message: '$error', ok: false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;

    return AlertDialog(
      title: Row(
        children: [
          const Icon(Icons.edit_outlined, size: 20),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              tr('编辑 MCP · ${widget.server.id}', 'Edit MCP · ${widget.server.id}'),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ],
      ),
      content: ConstrainedBox(
        constraints: const BoxConstraints(
          minWidth: 340,
          maxWidth: 640,
          maxHeight: 560,
        ),
        child: SizedBox(
          width: 580,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                TextField(
                  controller: _nameController,
                  enabled: !_busy,
                  decoration: InputDecoration(
                    labelText: tr('名称', 'Name'),
                  ),
                ),
                const SizedBox(height: 12),
                Row(
                  children: [
                    Text(
                      tr('传输方式', 'Transport'),
                      style: theme.textTheme.labelLarge,
                    ),
                    const SizedBox(width: 12),
                    SegmentedButton<McpTransport>(
                      segments: const [
                        ButtonSegment(
                          value: McpTransport.stdio,
                          label: Text('stdio'),
                          icon: Icon(Icons.terminal, size: 16),
                        ),
                        ButtonSegment(
                          value: McpTransport.http,
                          label: Text('HTTP'),
                          icon: Icon(Icons.http, size: 16),
                        ),
                      ],
                      selected: {_transport},
                      onSelectionChanged: _busy
                          ? null
                          : (set) => setState(() => _transport = set.first),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                if (_transport == McpTransport.http) ...[
                  TextField(
                    controller: _urlController,
                    enabled: !_busy,
                    decoration: const InputDecoration(
                      labelText: 'URL',
                      hintText: 'https://example.com/mcp',
                    ),
                  ),
                  const SizedBox(height: 12),
                ],
                TextField(
                  controller: _commandController,
                  enabled: !_busy,
                  decoration: InputDecoration(
                    labelText: _transport == McpTransport.http
                        ? tr('启动命令（可选）', 'Start command (optional)')
                        : tr('启动命令 (command)', 'Command'),
                    hintText: 'npx',
                  ),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: _argsController,
                  enabled: !_busy,
                  minLines: 1,
                  maxLines: 3,
                  decoration: InputDecoration(
                    labelText: tr('命令参数 (args)', 'Arguments'),
                    hintText: tr(
                      '空格分隔；含空格参数请每行一个',
                      'Space-separated, or one per line if args contain spaces',
                    ),
                  ),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: _cwdController,
                  enabled: !_busy,
                  decoration: InputDecoration(
                    labelText: tr('工作目录 (cwd，可选)', 'Working directory (cwd, optional)'),
                    suffixIcon: ValueListenableBuilder<TextEditingValue>(
                      valueListenable: _cwdController,
                      builder: (_, value, _) {
                        if (value.text.isEmpty) return const SizedBox.shrink();
                        return IconButton(
                          tooltip: tr('清空工作目录', 'Clear working directory'),
                          onPressed: _busy ? null : _cwdController.clear,
                          icon: const Icon(Icons.clear, size: 16),
                        );
                      },
                    ),
                  ),
                ),
                if (_transport == McpTransport.stdio) ...[
                  const SizedBox(height: 12),
                  TextField(
                    controller: _urlController,
                    enabled: !_busy,
                    decoration: InputDecoration(
                      labelText: tr('关联 URL（可选）', 'URL (optional)'),
                    ),
                  ),
                ],
                const SizedBox(height: 12),
                TextField(
                  controller: _notesController,
                  enabled: !_busy,
                  minLines: 1,
                  maxLines: 3,
                  decoration: InputDecoration(
                    labelText: tr('备注 (notes)', 'Notes'),
                  ),
                ),
                const SizedBox(height: 16),
                Row(
                  children: [
                    Text(
                      tr('环境变量 (env)', 'Environment Variables (env)'),
                      style: theme.textTheme.titleSmall,
                    ),
                    const Spacer(),
                    TextButton.icon(
                      onPressed: _busy ? null : _addEnvRow,
                      icon: const Icon(Icons.add, size: 16),
                      label: Text(tr('添加环境变量', 'Add env var')),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                if (_envRows.isEmpty)
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 10,
                    ),
                    decoration: BoxDecoration(
                      color: AppTheme.subtleBg(context),
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(color: AppTheme.hairline(context)),
                    ),
                    child: Text(
                      tr(
                        '暂无环境变量，点击右上角「添加环境变量」新增。',
                        'No environment variables yet. Click Add env var to create one.',
                      ),
                      style: theme.textTheme.bodySmall,
                    ),
                  )
                else
                  for (var i = 0; i < _envRows.length; i++) ...[
                    if (i > 0) const SizedBox(height: 8),
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.center,
                      children: [
                        Expanded(
                          flex: 4,
                          child: TextField(
                            controller: _envRows[i].keyController,
                            enabled: !_busy,
                            decoration: InputDecoration(
                              labelText: tr('变量名', 'Key'),
                              hintText: 'API_KEY',
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          flex: 5,
                          child: TextField(
                            controller: _envRows[i].valueController,
                            enabled: !_busy,
                            obscureText: _envRows[i].obscure,
                            decoration: InputDecoration(
                              labelText: tr('值', 'Value'),
                              suffixIcon: IconButton(
                                tooltip: _envRows[i].obscure
                                    ? tr('显示明文', 'Show plaintext')
                                    : tr('隐藏明文', 'Hide plaintext'),
                                onPressed: _busy
                                    ? null
                                    : () => setState(
                                        () => _envRows[i].obscure =
                                            !_envRows[i].obscure,
                                      ),
                                icon: Icon(
                                  _envRows[i].obscure
                                      ? Icons.visibility_outlined
                                      : Icons.visibility_off_outlined,
                                  size: 18,
                                ),
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(width: 4),
                        IconButton(
                          tooltip: tr('删除此行', 'Remove variable'),
                          onPressed: _busy ? null : () => _removeEnvRow(i),
                          icon: Icon(
                            Icons.delete_outline,
                            size: 18,
                            color: scheme.error,
                          ),
                        ),
                      ],
                    ),
                  ],
                if (_validationError != null) ...[
                  const SizedBox(height: 10),
                  Text(
                    _validationError!,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: scheme.error,
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: _busy ? null : () => Navigator.of(context).pop(),
          child: Text(tr('取消', 'Cancel')),
        ),
        FilledButton(
          onPressed: _busy ? null : _submit,
          child: _busy
              ? const SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : Text(tr('保存', 'Save')),
        ),
      ],
    );
  }
}

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../common/app_locale.dart';
import '../controllers/hub_controller.dart';
import '../models/mcp_transport.dart';
import '../services/repo_name.dart';
import '../widgets/hub_notice/hub_notice.dart';

class AddServerScreen extends StatefulWidget {
  const AddServerScreen({super.key});

  @override
  State<AddServerScreen> createState() => _AddServerScreenState();
}

class _AddServerScreenState extends State<AddServerScreen> {
  final _name = TextEditingController();
  final _repo = TextEditingController();
  final _command = TextEditingController();
  final _args = TextEditingController();
  final _url = TextEditingController();
  McpTransport _transport = McpTransport.stdio;
  bool _clone = true;
  bool _enabled = true;
  bool _busy = false;
  bool _nameEdited = false;
  bool _isDirty = false;
  bool _popWarningOpen = false;

  @override
  void initState() {
    super.initState();
    _repo.addListener(_onRepoChanged);
    _name.addListener(_syncDirty);
    _repo.addListener(_syncDirty);
    _command.addListener(_syncDirty);
    _args.addListener(_syncDirty);
    _url.addListener(_syncDirty);
  }

  @override
  void dispose() {
    _repo.removeListener(_onRepoChanged);
    _name.removeListener(_syncDirty);
    _repo.removeListener(_syncDirty);
    _command.removeListener(_syncDirty);
    _args.removeListener(_syncDirty);
    _url.removeListener(_syncDirty);
    _name.dispose();
    _repo.dispose();
    _command.dispose();
    _args.dispose();
    _url.dispose();
    super.dispose();
  }

  bool get _hasUnsavedChanges =>
      _name.text.trim().isNotEmpty ||
      _repo.text.trim().isNotEmpty ||
      _command.text.trim().isNotEmpty ||
      _args.text.trim().isNotEmpty ||
      _url.text.trim().isNotEmpty ||
      _transport != McpTransport.stdio ||
      !_clone ||
      !_enabled;

  void _syncDirty() {
    final next = _hasUnsavedChanges;
    if (next != _isDirty && mounted) {
      setState(() => _isDirty = next);
    }
  }

  Future<void> _handlePopInvoked(bool didPop, Object? _) async {
    if (didPop || _popWarningOpen || !mounted) return;
    _popWarningOpen = true;
    try {
      if (_busy) {
        await showDialog<void>(
          context: context,
          builder: (dialogCtx) => AlertDialog(
            title: Text(tr('正在添加或克隆 MCP', 'Adding or cloning MCP')),
            content: Text(
              tr(
                '当前正在执行仓库克隆或服务添加，请等待操作完成后再返回。',
                'A repository clone or server setup is currently in progress. Please wait until it finishes.',
              ),
            ),
            actions: [
              FilledButton(
                onPressed: () => Navigator.of(dialogCtx).pop(),
                child: Text(tr('知道了', 'OK')),
              ),
            ],
          ),
        );
        return;
      }
      if (_isDirty) {
        final discard = await showDialog<bool>(
          context: context,
          builder: (dialogCtx) => AlertDialog(
            title: Text(tr('放弃未保存的更改？', 'Discard unsaved changes?')),
            content: Text(
              tr(
                '表单中已有未保存的输入内容，确定要离开吗？',
                'You have unsaved changes in this form. Discard them and leave?',
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(dialogCtx).pop(false),
                child: Text(tr('继续编辑', 'Keep editing')),
              ),
              FilledButton(
                onPressed: () => Navigator.of(dialogCtx).pop(true),
                child: Text(tr('放弃并离开', 'Discard')),
              ),
            ],
          ),
        );
        if (discard == true && mounted) {
          Navigator.of(context).pop();
        }
      }
    } finally {
      _popWarningOpen = false;
    }
  }

  void _onRepoChanged() {
    if (_nameEdited) return;
    final inferred = RepoName.fromGitUrl(_repo.text);
    if (inferred == null) return;
    if (_name.text == inferred) return;
    _name.text = inferred;
    setState(() {});
  }

  String? get _inferredName => RepoName.fromGitUrl(_repo.text);

  Future<void> _submit() async {
    final hub = context.read<HubController>();
    setState(() => _busy = true);
    try {
      final args = _args.text
          .trim()
          .split(RegExp(r'\s+'))
          .where((e) => e.isNotEmpty)
          .toList();
      await hub.addServer(
        name: _name.text,
        transport: _transport,
        repoUrl: _repo.text,
        command: _command.text,
        args: args,
        url: _url.text,
        enabled: _enabled,
        cloneRepo: _clone,
      );
      if (!mounted) return;
      Navigator.of(context).pop();
    } catch (error) {
      if (!mounted) return;
      showHubNotice(context, message: '$error', ok: false);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final inferred = _inferredName;

    return PopScope(
      canPop: !_busy && !_isDirty,
      onPopInvokedWithResult: _handlePopInvoked,
      child: Scaffold(
        appBar: AppBar(title: Text(tr('添加 MCP', 'Add MCP'))),
        body: Align(
          alignment: Alignment.topCenter,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 720),
            child: ListView(
              padding: const EdgeInsets.all(16),
              children: [
          TextField(
            controller: _repo,
            decoration: InputDecoration(
              labelText: tr('Git 仓库 URL', 'Git repository URL'),
              hintText: 'https://github.com/org/mcp-server.git',
            ),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _name,
            onChanged: (_) {
              if (!_nameEdited) setState(() => _nameEdited = true);
            },
            decoration: InputDecoration(
              labelText: tr('名称（可选）', 'Name (optional)'),
              hintText: inferred ?? tr('自动使用仓库名', 'Use repository name automatically'),
              suffixIcon: _nameEdited
                  ? IconButton(
                      tooltip: tr('恢复仓库名', 'Restore repository name'),
                      onPressed: () {
                        final value = RepoName.fromGitUrl(_repo.text);
                        _name.text = value ?? '';
                        setState(() => _nameEdited = false);
                      },
                      icon: const Icon(Icons.restart_alt),
                    )
                  : null,
            ),
          ),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: Text(tr('克隆到 ~/.mcp-hub/servers', 'Clone to ~/.mcp-hub/servers')),
            value: _clone,
            onChanged: (v) => setState(() {
              _clone = v;
              _isDirty = _hasUnsavedChanges;
            }),
          ),
          const SizedBox(height: 8),
          SegmentedButton<McpTransport>(
            segments: const [
              ButtonSegment(
                value: McpTransport.stdio,
                label: Text('stdio'),
                icon: Icon(Icons.terminal),
              ),
              ButtonSegment(
                value: McpTransport.http,
                label: Text('HTTP'),
                icon: Icon(Icons.http),
              ),
            ],
            selected: {_transport},
            onSelectionChanged: (set) {
              setState(() {
                _transport = set.first;
                _isDirty = _hasUnsavedChanges;
              });
            },
          ),
          const SizedBox(height: 16),
          if (_transport == McpTransport.stdio) ...[
            TextField(
              controller: _command,
              decoration: InputDecoration(
                labelText: tr('启动命令 (command)', 'command'),
                hintText: 'npx',
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _args,
              decoration: InputDecoration(
                labelText: tr('命令参数 (args)', 'args'),
                hintText: '-y @scope/mcp-server',
              ),
            ),
          ] else ...[
            TextField(
              controller: _url,
              decoration: const InputDecoration(
                labelText: 'URL',
                hintText: 'https://example.com/mcp',
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _command,
              decoration: InputDecoration(
                labelText: tr('启动命令（可选）', 'Start command (optional)'),
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _args,
              decoration: InputDecoration(
                labelText: tr('启动参数', 'Start args'),
              ),
            ),
          ],
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: Text(tr('启用', 'Enabled')),
            subtitle: _transport == McpTransport.http
                ? Text(
                    tr(
                      '启用后，若填写了启动命令，Hub 会自动拉起该进程',
                      'When enabled, Hub starts the process if a start command is provided',
                    ),
                  )
                : Text(
                    tr(
                      '启用后，若填写了命令，Hub 会自动拉起该进程',
                      'When enabled, Hub starts the process if a command is provided',
                    ),
                  ),
            value: _enabled,
            onChanged: (v) => setState(() {
              _enabled = v;
              _isDirty = _hasUnsavedChanges;
            }),
          ),
          const SizedBox(height: 20),
          FilledButton(
            onPressed: _busy ? null : _submit,
            child: _busy
                ? const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : Text(tr('添加', 'Add')),
          ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

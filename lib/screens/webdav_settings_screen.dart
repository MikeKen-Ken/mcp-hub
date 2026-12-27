import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../common/app_locale.dart';
import '../common/app_motion.dart';
import '../common/app_theme.dart';
import '../controllers/hub_controller.dart';
import '../features/config_backup/config_backup.dart';
import '../webdav/webdav_config.dart';
import '../widgets/hub_notice/hub_notice.dart';

class WebDavSettingsScreen extends StatefulWidget {
  const WebDavSettingsScreen({super.key, this.embedded = false});

  final bool embedded;

  @override
  State<WebDavSettingsScreen> createState() => _WebDavSettingsScreenState();
}

class _WebDavSettingsScreenState extends State<WebDavSettingsScreen> {
  final _formKey = GlobalKey<FormState>();
  late final TextEditingController _urlController;
  late final TextEditingController _userController;
  late final TextEditingController _passController;
  late final TextEditingController _pathController;

  bool _enabled = false;
  bool _autoSync = true;
  bool _autoPull = true;
  int _pollSeconds = WebDavConfig.defaultPollIntervalSeconds;
  int _pushDebounceSeconds = WebDavConfig.defaultPushDebounceSeconds;
  bool _allowInsecureHttp = false;
  String? _confirmedInsecureUrl;
  bool _obscurePassword = true;
  bool _testing = false;
  bool _saving = false;
  bool _showPostSaveGuidance = false;
  String? _testResult;

  @override
  void initState() {
    super.initState();
    final config = context.read<HubController>().webDavConfig;
    _enabled = config.enabled;
    _autoSync = config.autoSync;
    _autoPull = config.autoPull;
    _pollSeconds = WebDavConfig.clampPollIntervalSeconds(
      config.pollIntervalSeconds,
    );
    _pushDebounceSeconds = WebDavConfig.clampPushDebounceSeconds(
      config.pushDebounceSeconds,
    );
    _allowInsecureHttp = config.allowInsecureHttp;
    if (_allowInsecureHttp &&
        WebDavConfig.isNonLoopbackHttpUrl(config.serverUrl)) {
      _confirmedInsecureUrl = config.serverUrl.trim();
    }
    _urlController = TextEditingController(text: config.serverUrl)
      ..addListener(_handleUrlChanged);
    _userController = TextEditingController(text: config.username);
    _passController = TextEditingController(text: config.password);
    _pathController = TextEditingController(text: config.remotePath);
  }

  void _handleUrlChanged() {
    final trimmed = _urlController.text.trim();
    if (_allowInsecureHttp && trimmed != _confirmedInsecureUrl) {
      setState(() {
        _allowInsecureHttp = false;
        _confirmedInsecureUrl = null;
      });
    } else if (mounted) {
      setState(() {});
    }
  }

  @override
  void dispose() {
    _urlController
      ..removeListener(_handleUrlChanged)
      ..dispose();
    _userController.dispose();
    _passController.dispose();
    _pathController.dispose();
    super.dispose();
  }

  WebDavConfig _buildConfig() {
    final url = _urlController.text.trim();
    return WebDavConfig(
      enabled: _enabled,
      serverUrl: url,
      username: _userController.text.trim(),
      password: _passController.text,
      remotePath: _pathController.text.trim().isEmpty
          ? WebDavConfig.defaultRemotePath
          : _pathController.text.trim(),
      autoSync: _autoSync,
      autoPull: _autoPull,
      pollIntervalSeconds: WebDavConfig.clampPollIntervalSeconds(_pollSeconds),
      pushDebounceSeconds: clampPushDebounceSeconds(_pushDebounceSeconds),
      allowInsecureHttp:
          _enabled &&
          WebDavConfig.isNonLoopbackHttpUrl(url) &&
          _allowInsecureHttp,
    );
  }

  int clampPushDebounceSeconds(int seconds) =>
      WebDavConfig.clampPushDebounceSeconds(seconds);

  Future<bool> _confirmInsecureHttpIfNeeded() async {
    final url = _urlController.text.trim();
    if (!_enabled || !WebDavConfig.isNonLoopbackHttpUrl(url)) {
      return true;
    }
    if (_allowInsecureHttp && _confirmedInsecureUrl == url) {
      return true;
    }
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(
          tr('安全警告：明文 HTTP 连接', 'Security Warning: Plaintext HTTP'),
        ),
        content: Text(
          tr(
            '当前服务器地址「$url」使用非本机环回的明文 http:// 协议，WebDAV 账号密码与同步内容在传输过程中可能被窃听或篡改。\n\n强烈建议改用 https://。确定要允许使用明文 HTTP 吗？',
            'The server URL "$url" uses non-loopback plaintext http://. Your WebDAV credentials and synced data could be exposed or tampered with over the network.\n\nHTTPS is strongly recommended. Allow insecure HTTP anyway?',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(tr('取消', 'Cancel')),
          ),
          FilledButton(
            style: AppTheme.destructiveButtonStyle(ctx),
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(tr('仍要使用 HTTP', 'Allow Insecure HTTP')),
          ),
        ],
      ),
    );
    if (!mounted) return false;
    if (confirmed == true) {
      setState(() {
        _allowInsecureHttp = true;
        _confirmedInsecureUrl = url;
      });
      return true;
    }
    return false;
  }

  Future<void> _testConnection() async {
    if (_testing || _saving) return;
    if (!_formKey.currentState!.validate()) return;
    if (!await _confirmInsecureHttpIfNeeded()) return;
    if (!mounted) return;
    setState(() {
      _testing = true;
      _testResult = null;
    });
    try {
      final ok = await context.read<HubController>().testWebDav(_buildConfig());
      if (!mounted) return;
      setState(() {
        _testResult = ok
            ? tr('连接成功', 'Connection successful')
            : tr(
                '连接失败，请检查地址与账号密码',
                'Connection failed; check the URL and credentials',
              );
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _testResult = tr('连接失败：$error', 'Connection failed: $error');
      });
    } finally {
      if (mounted) {
        setState(() => _testing = false);
      }
    }
  }

  Future<void> _save() async {
    if (_saving || _testing) return;
    if (!_formKey.currentState!.validate()) return;
    if (!await _confirmInsecureHttpIfNeeded()) return;
    if (!mounted) return;
    setState(() => _saving = true);
    try {
      final built = _buildConfig();
      await context.read<HubController>().saveWebDavConfig(built);
      if (!mounted) return;
      showHubNotice(
        context,
        message: !_enabled
            ? tr('已保存', 'Saved')
            : (!_autoSync && !_autoPull)
            ? tr('已保存，当前仅手动下载/上传', 'Saved; manual download/upload only')
            : tr('已保存', 'Saved'),
        ok: true,
      );
      if (built.enabled) {
        setState(() => _showPostSaveGuidance = true);
      } else if (!widget.embedded) {
        Navigator.pop(context);
      }
    } catch (error) {
      if (!mounted) return;
      showHubNotice(
        context,
        message: tr('保存失败：$error', 'Save failed: $error'),
        ok: false,
      );
    } finally {
      if (mounted) {
        setState(() => _saving = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final semantic = AppSemanticColors.of(context);

    final formBody = Form(
      key: _formKey,
      child: ListView(
        shrinkWrap: widget.embedded,
        physics: widget.embedded ? const NeverScrollableScrollPhysics() : null,
        padding: widget.embedded
            ? EdgeInsets.zero
            : const EdgeInsets.fromLTRB(16, 12, 16, 24),
        children: [
          if (!widget.embedded) ...[
            Card(
              clipBehavior: Clip.antiAlias,
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 10,
                ),
                child: Row(
                  children: [
                    const Icon(Icons.translate_outlined),
                    const SizedBox(width: 16),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            tr('界面语言', 'Interface Language'),
                            style: theme.textTheme.titleMedium,
                          ),
                          Text(
                            tr('默认使用简体中文', 'Defaults to Simplified Chinese'),
                            style: theme.textTheme.bodySmall,
                          ),
                        ],
                      ),
                    ),
                    SegmentedButton<AppLanguage>(
                      segments: const [
                        ButtonSegment(value: AppLanguage.zh, label: Text('中文')),
                        ButtonSegment(value: AppLanguage.en, label: Text('EN')),
                      ],
                      selected: {AppLocale.current},
                      onSelectionChanged: (selected) async {
                        await AppLocale.setLanguage(selected.first);
                        if (mounted) setState(() {});
                      },
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 12),
            Card(
              clipBehavior: Clip.antiAlias,
              child: ListTile(
                leading: const Icon(Icons.folder_zip_outlined),
                title: Text(tr('配置备份', 'Configuration Backup')),
                subtitle: Text(
                  tr(
                    '导出、恢复及自动备份本地 MCP 清单与文件夹资源',
                    'Export, restore, and automatically back up local MCP catalog and Folder resources',
                  ),
                ),
                trailing: const Icon(Icons.chevron_right),
                onTap: () =>
                    pushAppPage<void>(context, const ConfigBackupScreen()),
              ),
            ),
            const SizedBox(height: 12),
          ],
          Card(
            child: SwitchListTile(
              title: Text(
                tr('启用 WebDAV 下载/上传', 'Enable WebDAV Download/Upload'),
              ),
              subtitle: Text(
                tr(
                  '连接配置仅保存在本机，密码绝不会上传',
                  'Connection settings stay on this computer; the password is never uploaded',
                ),
              ),
              value: _enabled,
              onChanged: (v) => setState(() {
                _enabled = v;
                if (!v) _showPostSaveGuidance = false;
              }),
            ),
          ),
          if (_enabled) ...[
            const SizedBox(height: 12),
            TextFormField(
              controller: _urlController,
              decoration: InputDecoration(
                labelText: tr('服务器地址', 'Server URL'),
                hintText: 'https://dav.jianguoyun.com/dav/',
              ),
              validator: (v) {
                if (!_enabled) return null;
                if (v == null || v.trim().isEmpty) {
                  return tr('请输入服务器地址', 'Enter a server URL');
                }
                return null;
              },
            ),
            if (WebDavConfig.isNonLoopbackHttpUrl(_urlController.text)) ...[
              const SizedBox(height: 8),
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 8,
                ),
                decoration: BoxDecoration(
                  color: semantic.warningContainer,
                  borderRadius: BorderRadius.circular(AppRadius.sm),
                  border: Border.all(
                    color: semantic.warning.withValues(alpha: 0.45),
                  ),
                ),
                child: Row(
                  children: [
                    Icon(
                      Icons.warning_amber_outlined,
                      size: 16,
                      color: semantic.onWarningContainer,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        _allowInsecureHttp
                            ? tr(
                                '已确认允许非环回明文 HTTP（建议使用 HTTPS）。',
                                'Non-loopback plaintext HTTP confirmed (HTTPS recommended).',
                              )
                            : tr(
                                '非环回明文 http:// 存在凭据泄露风险，测试或保存时需明确确认。',
                                'Non-loopback plaintext http:// risks exposing credentials; explicit confirmation is required on test or save.',
                              ),
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: semantic.onWarningContainer,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
            const SizedBox(height: 12),
            TextFormField(
              controller: _userController,
              decoration: InputDecoration(
                labelText: tr('用户名', 'Username'),
              ),
              validator: (v) {
                if (!_enabled) return null;
                if (v == null || v.trim().isEmpty) {
                  return tr('请输入用户名', 'Enter a username');
                }
                return null;
              },
            ),
            const SizedBox(height: 12),
            TextFormField(
              controller: _passController,
              obscureText: _obscurePassword,
              decoration: InputDecoration(
                labelText: tr('密码 / 应用专用密码', 'Password / App Password'),
                suffixIcon: IconButton(
                  onPressed: () =>
                      setState(() => _obscurePassword = !_obscurePassword),
                  icon: Icon(
                    _obscurePassword
                        ? Icons.visibility_outlined
                        : Icons.visibility_off_outlined,
                  ),
                ),
              ),
              validator: (v) {
                if (!_enabled) return null;
                if (v == null || v.isEmpty) {
                  return tr('请输入密码', 'Enter a password');
                }
                return null;
              },
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _pathController,
              decoration: InputDecoration(
                labelText: tr('远端目录', 'Remote directory'),
                hintText: WebDavConfig.defaultRemotePath,
              ),
            ),
            const SizedBox(height: 8),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(tr('变更后自动上传', 'Upload changes automatically')),
              subtitle: Text(
                tr(
                  '将 MCP 清单打包为 catalog.zip 并覆盖远端副本',
                  'Package the MCP catalog as catalog.zip and replace the remote copy',
                ),
              ),
              value: _autoSync,
              onChanged: (v) => setState(() => _autoSync = v),
            ),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(
                tr('启动与定时自动合并', 'Merge automatically on startup / schedule'),
              ),
              subtitle: Text(
                tr(
                  '下载 catalog.zip 并与本地合并，不整包覆盖',
                  'Download catalog.zip and merge it with local data without replacing the whole package',
                ),
              ),
              value: _autoPull,
              onChanged: (v) => setState(() => _autoPull = v),
            ),
            ListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(
                tr(
                  '自动合并间隔：$_pollSeconds 秒',
                  'Merge interval: ${_pollSeconds}s',
                ),
                style: AppTypography.tabularFigures(theme.textTheme.titleSmall!),
              ),
              subtitle: Slider(
                min: WebDavConfig.minPollIntervalSeconds.toDouble(),
                max: WebDavConfig.maxPollIntervalSeconds.toDouble(),
                divisions: 9,
                value: _pollSeconds.toDouble(),
                label: '${_pollSeconds}s',
                onChanged: (v) => setState(() => _pollSeconds = v.round()),
              ),
            ),
            ListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(
                tr(
                  '自动上传防抖：$_pushDebounceSeconds 秒',
                  'Upload debounce: ${_pushDebounceSeconds}s',
                ),
                style: AppTypography.tabularFigures(theme.textTheme.titleSmall!),
              ),
              subtitle: Slider(
                min: WebDavConfig.minPushDebounceSeconds.toDouble(),
                max: WebDavConfig.maxPushDebounceSeconds.toDouble(),
                divisions: 11,
                value: _pushDebounceSeconds.toDouble(),
                label: '${_pushDebounceSeconds}s',
                onChanged: (v) =>
                    setState(() => _pushDebounceSeconds = v.round()),
              ),
            ),
            const SizedBox(height: 8),
            Align(
              alignment: Alignment.centerLeft,
              child: OutlinedButton.icon(
                onPressed: _testing || _saving ? null : _testConnection,
                icon: _testing
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.wifi_tethering),
                label: Text(tr('测试连接', 'Test connection')),
              ),
            ),
            if (_testResult != null) ...[
              const SizedBox(height: 8),
              Text(_testResult!),
            ],
            const SizedBox(height: 12),
            Text(
              tr(
                '在新电脑上设置同一 WebDAV，选择「下载 Hub 配置」。手动上传和下载包括服务开关、启动选项、路径、Hub 偏好、客户端资源与插件。WebDAV 设置、内置 hubMCP 和 MCP 环境变量值不上传。缺少的值在同步中心补填。合并与自动同步不迁移新增偏好。',
                'Set up WebDAV locally and choose Download Hub configuration. Manual transfers include server flags, paths, preferences, client files and plugins. WebDAV settings, built-in hubMCP and environment values stay local. Fill missing values in Sync. Merge and automatic sync exclude new preferences.',
              ),
              style: theme.textTheme.bodySmall,
            ),
          ],
          if (_showPostSaveGuidance) ...[
            const SizedBox(height: 14),
            Container(
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(
                color: semantic.warningContainer,
                borderRadius: BorderRadius.circular(AppRadius.md),
                border: Border.all(
                  color: semantic.warning.withValues(alpha: 0.45),
                ),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Icon(
                        Icons.warning_amber_outlined,
                        size: 18,
                        color: semantic.onWarningContainer,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          tr(
                            'WebDAV 已保存 — 请按本机场景选择下一步',
                            'WebDAV Saved — Choose Your Next Step',
                          ),
                          style: theme.textTheme.titleSmall?.copyWith(
                            color: semantic.onWarningContainer,
                          ),
                        ),
                      ),
                      IconButton(
                        tooltip: tr('关闭提示', 'Dismiss'),
                        visualDensity: VisualDensity.compact,
                        onPressed: () =>
                            setState(() => _showPostSaveGuidance = false),
                        icon: Icon(
                          Icons.close,
                          size: 16,
                          color: semantic.onWarningContainer,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  Text(
                    tr(
                      '• 若这是新电脑或当前本地清单为空：请先前往「同步中心」点击「下载 Hub 配置」，切勿在下载前触发自动上传空清单覆盖云端配置。\n'
                          '• 若这是已有本地配置的主力电脑：请前往「同步中心」按需点击「上传 Hub 配置」或「合并 Hub 配置」。',
                      '• New machine or empty local catalog: Go to Sync Hub and click “Download Hub configuration” first. Never auto-upload an empty local catalog before downloading.\n'
                          '• Primary machine with existing local setup: Go to Sync Hub and click “Upload Hub configuration” or “Merge Hub configuration”.',
                    ),
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: semantic.onWarningContainer,
                    ),
                  ),
                  if (!widget.embedded) ...[
                    const SizedBox(height: 10),
                    Align(
                      alignment: Alignment.centerRight,
                      child: OutlinedButton(
                        onPressed: () => Navigator.pop(context),
                        child: Text(tr('返回', 'Back')),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ],
          const SizedBox(height: 20),
          FilledButton(
            onPressed: _saving || _testing ? null : _save,
            child: _saving
                ? const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : Text(tr('保存', 'Save')),
          ),
        ],
      ),
    );

    final constrained = Align(
      alignment: widget.embedded ? Alignment.topLeft : Alignment.topCenter,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 760),
        child: formBody,
      ),
    );

    if (widget.embedded) return constrained;
    return Scaffold(
      appBar: AppBar(title: Text(tr('WebDAV 下载/上传', 'WebDAV Download/Upload'))),
      body: constrained,
    );
  }
}

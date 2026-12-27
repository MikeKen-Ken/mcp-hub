import 'dart:async';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';

import '../../common/app_locale.dart';
import '../../common/app_theme.dart';
import '../../common/package_time.dart';
import '../../controllers/hub_controller.dart';
import '../../widgets/empty_state_view.dart';
import '../../widgets/hub_notice/hub_notice.dart';
import '../../widgets/sync_confirm/sync_confirm.dart';
import '../hub_configuration/widgets/hub_configuration_bulk_card.dart';
import 'change_diff_service.dart';
import 'diff_models.dart';
import 'line_diff_engine.dart';
import 'widgets/diff_file_list_pane.dart';
import 'widgets/diff_viewer_pane.dart';

/// Git-like Change Comparison Center ("变更对比"):
/// 1) Uncommitted edits vs last sync baseline,
/// 2) Pending Apply preview (cache vs live),
/// 3) Backup archive history comparison + single-file restore.
class ChangeDiffScreen extends StatefulWidget {
  const ChangeDiffScreen({
    super.key,
    this.initialMode = DiffCompareMode.uncommitted,
    this.serviceOverride,
    this.navToken = 0,
    this.viewerController,
  });

  final DiffCompareMode initialMode;
  final ChangeDiffService? serviceOverride;
  final int navToken;
  final DiffViewerController? viewerController;

  @override
  State<ChangeDiffScreen> createState() => _ChangeDiffScreenState();
}

class _ChangeDiffScreenState extends State<ChangeDiffScreen> {
  late DiffCompareMode _mode;
  DiffSummary? _summary;
  bool _computing = false;
  String? _error;

  String? _selectedKey;
  TextDiffResult? _selectedTextDiff;
  bool _loadingFileDiff = false;

  final TextEditingController _searchController = TextEditingController();
  final FocusNode _fileSearchFocusNode = FocusNode();
  final FocusNode _keyboardFocusNode = FocusNode();
  late final DiffViewerController _ownViewerController = DiffViewerController();
  DiffViewerController get _viewerController =>
      widget.viewerController ?? _ownViewerController;

  String _searchQuery = '';
  FileChangeStatus? _statusFilter;
  DiffViewLayout _layout = DiffViewLayout.unified;
  bool _showFullFile = false;
  bool _wordWrap = true;
  bool _maskSecrets = true;

  int _reloadToken = 0;
  int _fileDiffToken = 0;

  List<BackupArchiveOption> _archives = const [];
  String? _selectedBeforeZipPath;
  String? _selectedAfterZipPath; // null => compare against current live config

  ChangeDiffService get _service =>
      widget.serviceOverride ?? context.read<HubController>().changeDiff;

  HubController? _maybeHub(BuildContext context) {
    try {
      return Provider.of<HubController>(context, listen: false);
    } on ProviderNotFoundException {
      return null;
    }
  }

  @override
  void initState() {
    super.initState();
    _mode = widget.initialMode;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _keyboardFocusNode.requestFocus();
      unawaited(_reload());
    });
  }

  @override
  void dispose() {
    _searchController.dispose();
    _fileSearchFocusNode.dispose();
    _keyboardFocusNode.dispose();
    super.dispose();
  }

  @override
  void didUpdateWidget(covariant ChangeDiffScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    final navChanged = oldWidget.navToken != widget.navToken;
    final modeChanged =
        oldWidget.initialMode != widget.initialMode &&
        widget.initialMode != _mode;
    if (modeChanged || (navChanged && widget.initialMode != _mode)) {
      setState(() {
        _mode = widget.initialMode;
        _selectedKey = null;
        _selectedTextDiff = null;
        _searchQuery = '';
        _statusFilter = null;
        _searchController.clear();
      });
      if (navChanged) {
        _keyboardFocusNode.requestFocus();
      }
      unawaited(_reload());
    } else if (navChanged) {
      _keyboardFocusNode.requestFocus();
      unawaited(_reload());
    }
  }

  void _stepSelectedFile(int delta) {
    final summary = _summary;
    if (summary == null) return;
    final visible = DiffFileListPane.visibleFileOrder(
      summary,
      searchQuery: _searchQuery,
      statusFilter: _statusFilter,
    );
    if (visible.isEmpty) return;
    final currentIdx = _selectedKey == null
        ? -1
        : visible.indexWhere((e) => e.key == _selectedKey);
    final nextIdx = currentIdx < 0
        ? (delta > 0 ? 0 : visible.length - 1)
        : (currentIdx + delta).clamp(0, visible.length - 1);
    if (nextIdx == currentIdx && currentIdx >= 0) return;
    unawaited(_loadDiffForItem(visible[nextIdx]));
  }

  KeyEventResult _handleKeyEvent(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    final isCtrlOrMeta =
        HardwareKeyboard.instance.isControlPressed ||
        HardwareKeyboard.instance.isMetaPressed;
    final isAlt = HardwareKeyboard.instance.isAltPressed;
    final isShift = HardwareKeyboard.instance.isShiftPressed;

    if (isCtrlOrMeta && !isAlt && event.logicalKey == LogicalKeyboardKey.keyF) {
      if (event is KeyDownEvent && _selectedItem != null) {
        _viewerController.openSearch();
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    }

    if (!isCtrlOrMeta && !isAlt && event.logicalKey == LogicalKeyboardKey.f7) {
      final handled = isShift
          ? _viewerController.previousHunk()
          : _viewerController.nextHunk();
      return handled ? KeyEventResult.handled : KeyEventResult.ignored;
    }

    final primaryContext = FocusManager.instance.primaryFocus?.context;
    final isEditingText =
        primaryContext != null &&
        (primaryContext.widget is EditableText ||
            primaryContext.findAncestorWidgetOfExactType<EditableText>() !=
                null ||
            primaryContext.findAncestorStateOfType<EditableTextState>() !=
                null);
    final canStepFileWithArrow =
        !isEditingText || _fileSearchFocusNode.hasFocus;

    if (!isCtrlOrMeta && !isAlt && canStepFileWithArrow) {
      if (event.logicalKey == LogicalKeyboardKey.arrowDown) {
        _stepSelectedFile(1);
        return KeyEventResult.handled;
      }
      if (event.logicalKey == LogicalKeyboardKey.arrowUp) {
        _stepSelectedFile(-1);
        return KeyEventResult.handled;
      }
    }

    if (!isCtrlOrMeta && !isAlt && !isEditingText) {
      if (event.logicalKey == LogicalKeyboardKey.keyJ) {
        _stepSelectedFile(1);
        return KeyEventResult.handled;
      }
      if (event.logicalKey == LogicalKeyboardKey.keyK) {
        _stepSelectedFile(-1);
        return KeyEventResult.handled;
      }
      if (event.logicalKey == LogicalKeyboardKey.keyN) {
        return _viewerController.nextHunk()
            ? KeyEventResult.handled
            : KeyEventResult.ignored;
      }
      if (event.logicalKey == LogicalKeyboardKey.keyP) {
        return _viewerController.previousHunk()
            ? KeyEventResult.handled
            : KeyEventResult.ignored;
      }
    }

    return KeyEventResult.ignored;
  }

  Future<void> _reload() async {
    if (!mounted) return;
    final token = ++_reloadToken;
    setState(() {
      _computing = true;
      _error = null;
    });

    try {
      DiffSummary summary;
      switch (_mode) {
        case DiffCompareMode.uncommitted:
          summary = await _service.computeUncommittedDiff();
        case DiffCompareMode.pendingApply:
          summary = await _service.computePendingApplyDiff();
        case DiffCompareMode.backupHistory:
          final listed = await _service.listBackupArchives();
          if (!mounted || token != _reloadToken) return;
          _archives = listed;
          if (_selectedBeforeZipPath == null && listed.isNotEmpty) {
            _selectedBeforeZipPath = listed.first.path;
          }
          if (_selectedBeforeZipPath == null) {
            summary = DiffSummary(
              mode: DiffCompareMode.backupHistory,
              beforeLabel: tr('历史备份', 'Backup Archive'),
              afterLabel: tr('当前本地配置', 'Current Local Config'),
              computedAt: DateTime.now(),
              hasBaseline: false,
              baselineNote: tr(
                '当前备份目录暂无历史备份，可点击「选择备份文件…」手动挑选任意 .zip 备份包。',
                'No backup archives found in the auto-backup folder. Choose any .zip backup file manually.',
              ),
            );
          } else {
            summary = await _service.computeBackupDiff(
              beforeZipPath: _selectedBeforeZipPath!,
              afterZipPath: _selectedAfterZipPath,
            );
          }
      }

      if (!mounted || token != _reloadToken) return;
      FileDiffItem? nextSelection;
      if (summary.items.isNotEmpty) {
        final existingIdx = _selectedKey == null
            ? -1
            : summary.items.indexWhere((item) => item.key == _selectedKey);
        nextSelection = existingIdx >= 0
            ? summary.items[existingIdx]
            : summary.items.first;
      }

      setState(() {
        _summary = summary;
        _selectedKey = nextSelection?.key;
        _selectedTextDiff = null;
        _computing = false;
      });

      if (nextSelection != null) {
        await _loadDiffForItem(nextSelection);
      }
    } catch (error) {
      if (!mounted || token != _reloadToken) return;
      setState(() {
        _computing = false;
        _error = '$error';
      });
    }
  }

  Future<void> _loadDiffForItem(FileDiffItem item) async {
    final token = ++_fileDiffToken;
    final mask = _maskSecrets;
    setState(() {
      _selectedKey = item.key;
      _loadingFileDiff = true;
      _selectedTextDiff = null;
    });
    final result = await _service.loadTextDiff(
      item,
      maskSecrets: mask,
      contextLines: 3,
    );
    if (!mounted || token != _fileDiffToken || _selectedKey != item.key) return;
    setState(() {
      _selectedTextDiff = result;
      _loadingFileDiff = false;
    });
  }

  Future<void> _captureBaseline() async {
    final result = await _service.captureSyncBaseline();
    if (!mounted) return;
    showHubNotice(context, message: result.message, ok: result.ok);
    if (result.ok) {
      await _reload();
    }
  }

  Future<void> _uploadHubFromDiff(HubController hub) async {
    final confirmed = await confirmRemoteOverwrite(
      context,
      scope: tr(
        'Hub 配置、服务开关和路径、客户端资源、Antigravity 和 Codex 插件。环境变量只传名称。命令参数、URL 和文件内容会原样上传，请先确认没有写入密钥。',
        'Hub settings, service flags and paths, client files, Antigravity and Codex plugins. Only environment names are sent. Check arguments, URLs and files for secrets.',
      ),
      loadWarningBanner: () async {
        final remoteCatAt = await hub.peekRemoteCatalogUploadedAt();
        final localCatAt = hub.webDavSync.catalogUploadedAt;
        if (remoteCatAt != null &&
            (localCatAt == null || remoteCatAt.isAfter(localCatAt))) {
          return tr(
            '远端 MCP 清单似乎比本机更新（${formatPackageTime(remoteCatAt)}），建议先「合并 Hub 配置」再上传。',
            'Remote Catalog appears newer (${formatPackageTime(remoteCatAt)}). Consider running “Merge Hub configuration” before uploading.',
          );
        }
        return null;
      },
    );
    if (!confirmed || !mounted) return;
    final result = await hub.hubConfiguration.upload();
    if (!mounted) return;
    showHubNotice(context, message: result.message, ok: result.ok);
    if (result.ok) {
      await _reload();
    }
  }

  Future<void> _applyFolderResourcesFromDiff(HubController hub) async {
    final confirmed = await confirmFolderResourcesApply(context);
    if (!confirmed || !mounted) return;
    final result = await hub.applyAllResourcesFromCache();
    if (!mounted) return;
    showHubNotice(context, message: result.message, ok: result.ok);
    if (result.ok) {
      await _reload();
    }
  }

  Future<void> _pickCustomBackupZip({required bool isBefore}) async {
    final file = await openFile(
      acceptedTypeGroups: [
        const XTypeGroup(label: 'zip', extensions: ['zip']),
      ],
    );
    if (file == null || !mounted) return;
    setState(() {
      if (isBefore) {
        _selectedBeforeZipPath = file.path;
      } else {
        _selectedAfterZipPath = file.path;
      }
    });
    await _reload();
  }

  Future<void> _restoreSelectedFile(FileDiffItem item) async {
    final res = widget.serviceOverride == null
        ? await context.read<HubController>().restoreDiffFile(item)
        : await _service.restoreFileFromBefore(item);
    if (!mounted) return;
    showHubNotice(context, message: res.message, ok: res.ok);
    if (res.ok) {
      await _reload();
    }
  }

  FileDiffItem? get _selectedItem {
    final items = _summary?.items;
    if (items == null || _selectedKey == null) return null;
    final idx = items.indexWhere((e) => e.key == _selectedKey);
    return idx < 0 ? null : items[idx];
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final summary = _summary;

    return Focus(
      focusNode: _keyboardFocusNode,
      autofocus: true,
      skipTraversal: true,
      onKeyEvent: _handleKeyEvent,
      child: Align(
        alignment: Alignment.topCenter,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 1280),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(24, 20, 24, 20),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _buildTopToolbar(context, summary),
                if (_mode == DiffCompareMode.backupHistory) ...[
                  const SizedBox(height: 10),
                  _buildBackupPickerBar(context),
                ],
                if (summary != null && summary.hasBaseline) ...[
                  const SizedBox(height: 10),
                  _buildCompareContextStrip(context, summary),
                ],
                const SizedBox(height: 12),
                Expanded(
                  child: _computing && summary == null
                      ? const Center(child: CircularProgressIndicator())
                      : _error != null
                      ? _buildErrorState(context, scheme)
                      : summary == null
                      ? const SizedBox.shrink()
                      : !summary.hasBaseline
                      ? _buildNoBaselineState(context, summary)
                      : !summary.hasChanges
                      ? _buildCleanState(context, summary)
                      : Card(
                          clipBehavior: Clip.antiAlias,
                          child: LayoutBuilder(
                            builder: (context, constraints) {
                              final selected = _selectedItem;
                              final fileList = DiffFileListPane(
                                summary: summary,
                                selectedKey: _selectedKey,
                                searchController: _searchController,
                                searchFocusNode: _fileSearchFocusNode,
                                searchQuery: _searchQuery,
                                statusFilter: _statusFilter,
                                onSearchChanged: (v) =>
                                    setState(() => _searchQuery = v),
                                onStatusFilterChanged: (s) =>
                                    setState(() => _statusFilter = s),
                                onSelect: _loadDiffForItem,
                              );
                              final viewer = DiffViewerPane(
                                controller: _viewerController,
                                item: selected,
                              textDiff: _selectedTextDiff,
                              loadingDiff: _loadingFileDiff,
                              layout: _layout,
                              showFullFile: _showFullFile,
                              wordWrap: _wordWrap,
                              maskSecrets: _maskSecrets,
                              onLayoutChanged: (v) =>
                                  setState(() => _layout = v),
                              onShowFullFileChanged: (v) =>
                                  setState(() => _showFullFile = v),
                              onWordWrapChanged: (v) =>
                                  setState(() => _wordWrap = v),
                              onMaskSecretsChanged: (v) {
                                setState(() => _maskSecrets = v);
                                if (selected != null) {
                                  unawaited(_loadDiffForItem(selected));
                                }
                              },
                              onRestoreFile: _restoreSelectedFile,
                            );
                            if (constraints.maxWidth >= 820) {
                              return Row(
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  SizedBox(width: 310, child: fileList),
                                  const VerticalDivider(width: 1),
                                  Expanded(child: viewer),
                                ],
                              );
                            }
                            if (constraints.maxHeight < 290) {
                              return SingleChildScrollView(
                                child: Column(
                                  crossAxisAlignment:
                                      CrossAxisAlignment.stretch,
                                  children: [
                                    SizedBox(height: 160, child: fileList),
                                    const Divider(height: 1),
                                    SizedBox(height: 220, child: viewer),
                                  ],
                                ),
                              );
                            }
                            final listHeight = (constraints.maxHeight * 0.40)
                                .clamp(124.0, 220.0);
                            return Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                SizedBox(height: listHeight, child: fileList),
                                const Divider(height: 1),
                                Expanded(child: viewer),
                              ],
                            );
                          },
                        ),
                      ),
              ),
            ],
          ),
        ),
      ),
    ),
    );
  }

  Widget _buildModeCta(BuildContext context) {
    if (_mode == DiffCompareMode.backupHistory) {
      return const SizedBox.shrink();
    }
    final hub = _maybeHub(context);

    Widget buildButton(bool busy, bool supported, bool webDavReady) {
      if (_mode == DiffCompareMode.uncommitted) {
        return FilledButton.icon(
          onPressed:
              hub == null || _computing || !supported || !webDavReady || busy
              ? null
              : () => _uploadHubFromDiff(hub),
          icon: const Icon(Icons.cloud_upload_outlined, size: 16),
          label: Text(tr('上传 Hub 配置', 'Upload Hub configuration')),
        );
      }
      return FilledButton.icon(
        onPressed: hub == null || _computing || !supported || busy
            ? null
            : () => _applyFolderResourcesFromDiff(hub),
        icon: const Icon(Icons.install_desktop_outlined, size: 16),
        label: Text(tr('应用文件夹资源', 'Apply Folder resources')),
      );
    }

    if (hub == null) {
      return buildButton(false, false, false);
    }
    return ListenableBuilder(
      listenable: Listenable.merge([
        hub.hubConfiguration,
        hub.webDavSync,
        hub.skillSync,
        hub.antigravityPlugins,
      ]),
      builder: (context, _) => buildButton(
        hub.isSyncBusy,
        hub.isDesktopSupported,
        hub.isWebDavReady,
      ),
    );
  }

  Widget _buildTopToolbar(BuildContext context, DiffSummary? summary) {
    final theme = Theme.of(context);
    return Wrap(
      spacing: 12,
      runSpacing: 10,
      alignment: WrapAlignment.spaceBetween,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              tr('变更对比', 'Changes & Diff'),
              style: theme.textTheme.headlineSmall,
            ),
            const SizedBox(height: 2),
            Text(_mode.description, style: theme.textTheme.bodySmall),
          ],
        ),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            SegmentedButton<DiffCompareMode>(
              showSelectedIcon: false,
              segments: [
                for (final m in DiffCompareMode.values)
                  ButtonSegment(value: m, label: Text(m.label)),
              ],
              selected: {_mode},
              onSelectionChanged: (set) {
                setState(() {
                  _mode = set.first;
                  _selectedKey = null;
                  _selectedTextDiff = null;
                  _searchQuery = '';
                  _statusFilter = null;
                  _searchController.clear();
                });
                unawaited(_reload());
              },
            ),
            OutlinedButton.icon(
              onPressed: _computing ? null : _reload,
              icon: const Icon(Icons.refresh, size: 16),
              label: Text(tr('刷新', 'Refresh')),
            ),
            if (_mode == DiffCompareMode.uncommitted)
              FilledButton.tonalIcon(
                onPressed: _computing ? null : _captureBaseline,
                icon: const Icon(Icons.bookmark_added_outlined, size: 16),
                label: Text(
                  summary?.hasBaseline == true
                      ? tr('更新基线', 'Update Baseline')
                      : tr('建立基线', 'Capture Baseline'),
                ),
              ),
            _buildModeCta(context),
          ],
        ),
      ],
    );
  }

  Widget _buildBackupPickerBar(BuildContext context) {
    final theme = Theme.of(context);
    final items = <DropdownMenuItem<String>>[
      for (final opt in _archives)
        DropdownMenuItem(
          value: opt.path,
          child: Text(
            '${opt.fileName} (${formatPackageTime(opt.modifiedAt)})',
            overflow: TextOverflow.ellipsis,
          ),
        ),
      if (_selectedBeforeZipPath != null &&
          !_archives.any((e) => e.path == _selectedBeforeZipPath))
        DropdownMenuItem(
          value: _selectedBeforeZipPath,
          child: Text(
            p.basename(_selectedBeforeZipPath!),
            overflow: TextOverflow.ellipsis,
          ),
        ),
    ];

    final afterItems = <DropdownMenuItem<String?>>[
      DropdownMenuItem<String?>(
        value: null,
        child: Text(tr('当前本地配置', 'Current Local Config')),
      ),
      for (final opt in _archives)
        DropdownMenuItem<String?>(
          value: opt.path,
          child: Text(opt.fileName, overflow: TextOverflow.ellipsis),
        ),
      if (_selectedAfterZipPath != null &&
          !_archives.any((e) => e.path == _selectedAfterZipPath))
        DropdownMenuItem<String?>(
          value: _selectedAfterZipPath,
          child: Text(
            p.basename(_selectedAfterZipPath!),
            overflow: TextOverflow.ellipsis,
          ),
        ),
    ];

    return Card(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        child: Wrap(
          spacing: 10,
          runSpacing: 8,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Text(tr('基准备份：', 'Base:'), style: theme.textTheme.labelMedium),
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 320),
              child: DropdownButtonFormField<String>(
                key: ValueKey(_selectedBeforeZipPath),
                initialValue: _selectedBeforeZipPath,
                isExpanded: true,
                decoration: const InputDecoration(isDense: true),
                items: items,
                hint: Text(tr('选择历史备份…', 'Select backup…')),
                onChanged: (value) {
                  setState(() => _selectedBeforeZipPath = value);
                  unawaited(_reload());
                },
              ),
            ),
            OutlinedButton.icon(
              onPressed: () => _pickCustomBackupZip(isBefore: true),
              icon: const Icon(Icons.folder_open_outlined, size: 15),
              label: Text(tr('选择备份文件…', 'Choose zip…')),
            ),
            Icon(
              Icons.arrow_forward,
              size: 16,
              color: theme.colorScheme.onSurfaceVariant,
            ),
            Text(tr('对比目标：', 'Target:'), style: theme.textTheme.labelMedium),
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 260),
              child: DropdownButtonFormField<String?>(
                key: ValueKey(_selectedAfterZipPath),
                initialValue: _selectedAfterZipPath,
                isExpanded: true,
                decoration: const InputDecoration(isDense: true),
                items: afterItems,
                onChanged: (value) {
                  setState(() => _selectedAfterZipPath = value);
                  unawaited(_reload());
                },
              ),
            ),
            OutlinedButton.icon(
              onPressed: () => _pickCustomBackupZip(isBefore: false),
              icon: const Icon(Icons.folder_open_outlined, size: 15),
              label: Text(tr('选择目标…', 'Choose target…')),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildCompareContextStrip(BuildContext context, DiffSummary summary) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final semantic = AppSemanticColors.of(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
      decoration: BoxDecoration(
        color: semantic.subtleBg,
        borderRadius: BorderRadius.circular(AppRadius.md),
        border: Border.all(color: semantic.hairline),
      ),
      child: Row(
        children: [
          Icon(Icons.compare_arrows, size: 16, color: scheme.primary),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              '${summary.beforeLabel}  →  ${summary.afterLabel}',
              style: theme.textTheme.bodySmall?.copyWith(
                color: scheme.onSurface,
              ),
              overflow: TextOverflow.ellipsis,
            ),
          ),
          if (_computing)
            const SizedBox(
              width: 14,
              height: 14,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
        ],
      ),
    );
  }

  Widget _buildNoBaselineState(BuildContext context, DiffSummary summary) {
    return Card(
      child: EmptyStateView(
        icon: Icons.bookmark_border,
        title: tr('暂无对比基线', 'No Baseline Available'),
        subtitle: summary.baselineNote ?? '',
        actions: [
          if (_mode == DiffCompareMode.uncommitted)
            FilledButton.icon(
              onPressed: _captureBaseline,
              icon: const Icon(Icons.bookmark_added_outlined, size: 16),
              label: Text(tr('以当前配置建立基线', 'Capture Current as Baseline')),
            ),
          if (_mode == DiffCompareMode.uncommitted)
            OutlinedButton.icon(
              onPressed: () {
                setState(() => _mode = DiffCompareMode.backupHistory);
                unawaited(_reload());
              },
              icon: const Icon(Icons.history, size: 16),
              label: Text(tr('改为对比历史备份', 'Compare Backup History')),
            ),
          if (_mode == DiffCompareMode.backupHistory)
            FilledButton.icon(
              onPressed: () => _pickCustomBackupZip(isBefore: true),
              icon: const Icon(Icons.folder_open_outlined, size: 16),
              label: Text(tr('选择备份文件…', 'Choose Backup Zip…')),
            ),
        ],
      ),
    );
  }

  Widget _buildCleanState(BuildContext context, DiffSummary summary) {
    final semantic = AppSemanticColors.of(context);
    return Card(
      child: EmptyStateView(
        icon: Icons.check_circle_outline,
        iconColor: semantic.success,
        title: tr('没有检测到文件变更', 'No File Changes Detected'),
        subtitle: '${summary.beforeLabel}  ↔  ${summary.afterLabel}',
      ),
    );
  }

  Widget _buildErrorState(BuildContext context, ColorScheme scheme) {
    return Card(
      child: EmptyStateView(
        icon: Icons.error_outline,
        iconColor: scheme.error,
        title: tr('加载变更对比失败', 'Failed to compute diff'),
        subtitle: _error ?? '',
        actions: [
          OutlinedButton.icon(
            onPressed: _reload,
            icon: const Icon(Icons.refresh, size: 16),
            label: Text(tr('重试', 'Retry')),
          ),
        ],
      ),
    );
  }
}

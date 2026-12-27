import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

import '../../../common/app_locale.dart';
import '../../../common/app_theme.dart';
import '../../../services/directory_opener.dart';
import '../../../widgets/hub_notice/hub_notice.dart';
import '../diff_models.dart';
import '../line_diff_engine.dart';

enum DiffViewLayout { unified, split }

class DiffViewerController {
  bool Function()? _onNextHunk;
  bool Function()? _onPreviousHunk;
  VoidCallback? _onOpenSearch;
  VoidCallback? _onCloseSearch;

  int activeHunkIndex = -1;
  int hunkCount = 0;
  bool searchOpen = false;
  int matchCount = 0;
  int activeMatchIndex = -1;

  bool nextHunk() => _onNextHunk?.call() ?? false;
  bool previousHunk() => _onPreviousHunk?.call() ?? false;
  void openSearch() => _onOpenSearch?.call();
  void closeSearch() => _onCloseSearch?.call();
}

class DiffViewerPane extends StatefulWidget {
  const DiffViewerPane({
    super.key,
    required this.item,
    required this.textDiff,
    required this.loadingDiff,
    required this.layout,
    required this.showFullFile,
    required this.wordWrap,
    required this.maskSecrets,
    required this.onLayoutChanged,
    required this.onShowFullFileChanged,
    required this.onWordWrapChanged,
    required this.onMaskSecretsChanged,
    required this.onRestoreFile,
    this.controller,
  });

  final FileDiffItem? item;
  final TextDiffResult? textDiff;
  final bool loadingDiff;
  final DiffViewLayout layout;
  final bool showFullFile;
  final bool wordWrap;
  final bool maskSecrets;
  final ValueChanged<DiffViewLayout> onLayoutChanged;
  final ValueChanged<bool> onShowFullFileChanged;
  final ValueChanged<bool> onWordWrapChanged;
  final ValueChanged<bool> onMaskSecretsChanged;
  final Future<void> Function(FileDiffItem item) onRestoreFile;
  final DiffViewerController? controller;

  @override
  State<DiffViewerPane> createState() => _DiffViewerPaneState();
}

class _DiffViewerPaneState extends State<DiffViewerPane> {
  final ScrollController _verticalController = ScrollController();
  final ScrollController _horizontalController = ScrollController();
  final TextEditingController _searchController = TextEditingController();
  late final FocusNode _searchFocusNode = FocusNode(
    onKeyEvent: _handleSearchKeyEvent,
  );

  List<_RenderItem> _cachedUnifiedRows = const [];
  List<_RenderItem> _cachedSplitRows = const [];
  int _cachedUnifiedMaxCols = 0;
  int _cachedSplitMaxCols = 0;

  List<int> _hunkRowIndices = const [];
  int _activeHunkIndex = -1;

  bool _searchOpen = false;
  String _searchQuery = '';
  List<int> _matchRowIndices = const [];
  int _activeMatchIndex = -1;

  List<_RenderItem> get _activeRows => widget.layout == DiffViewLayout.unified
      ? _cachedUnifiedRows
      : _cachedSplitRows;

  void _syncControllerState() {
    final ctrl = widget.controller;
    if (ctrl == null) return;
    ctrl
      ..activeHunkIndex = _activeHunkIndex
      ..hunkCount = _hunkRowIndices.length
      ..searchOpen = _searchOpen
      ..matchCount = _matchRowIndices.length
      ..activeMatchIndex = _activeMatchIndex;
  }

  void _attachController(DiffViewerController? ctrl) {
    if (ctrl == null) return;
    ctrl._onNextHunk = _nextHunk;
    ctrl._onPreviousHunk = _previousHunk;
    ctrl._onOpenSearch = _openSearch;
    ctrl._onCloseSearch = _closeSearch;
    _syncControllerState();
  }

  void _detachController(DiffViewerController? ctrl) {
    if (ctrl == null) return;
    ctrl._onNextHunk = null;
    ctrl._onPreviousHunk = null;
    ctrl._onOpenSearch = null;
    ctrl._onCloseSearch = null;
  }

  void _rebuildCachedRows() {
    final diff = widget.textDiff;
    if (diff == null) {
      _cachedUnifiedRows = const [];
      _cachedSplitRows = const [];
      _cachedUnifiedMaxCols = 0;
      _cachedSplitMaxCols = 0;
      _hunkRowIndices = const [];
      _activeHunkIndex = -1;
      _recomputeSearchMatches(scrollToFirst: false);
      _syncControllerState();
      return;
    }
    if (widget.layout == DiffViewLayout.unified) {
      _cachedUnifiedRows = _buildUnifiedRenderItems(
        diff,
        showFullFile: widget.showFullFile,
      );
      _cachedUnifiedMaxCols = _maxVisualColsInRenderItems(_cachedUnifiedRows);
      _cachedSplitRows = const [];
      _cachedSplitMaxCols = 0;
      _hunkRowIndices = _computeHunkRowIndices(_cachedUnifiedRows);
    } else {
      _cachedSplitRows = _buildSplitRenderItems(
        diff,
        showFullFile: widget.showFullFile,
      );
      _cachedSplitMaxCols = _maxSplitSideVisualCols(_cachedSplitRows);
      _cachedUnifiedRows = const [];
      _cachedUnifiedMaxCols = 0;
      _hunkRowIndices = _computeHunkRowIndices(_cachedSplitRows);
    }
    if (_activeHunkIndex >= _hunkRowIndices.length) {
      _activeHunkIndex = _hunkRowIndices.isEmpty ? -1 : 0;
    }
    _recomputeSearchMatches(scrollToFirst: false);
    _syncControllerState();
  }

  List<int> _computeHunkRowIndices(List<_RenderItem> rows) {
    final indices = <int>[];
    if (!widget.showFullFile) {
      for (var i = 0; i < rows.length; i++) {
        if (rows[i].hunkHeader != null) {
          indices.add(i);
        }
      }
      return indices;
    }
    var inChangeRun = false;
    for (var i = 0; i < rows.length; i++) {
      final row = rows[i];
      final isChanged = row.unifiedLine != null
          ? row.unifiedLine!.kind != DiffLineKind.context
          : row.splitRow != null &&
                ((row.splitRow!.left?.kind ?? DiffLineKind.context) !=
                        DiffLineKind.context ||
                    (row.splitRow!.right?.kind ?? DiffLineKind.context) !=
                        DiffLineKind.context);
      if (isChanged && !inChangeRun) {
        indices.add(i);
      }
      inChangeRun = isChanged;
    }
    return indices;
  }

  @override
  void initState() {
    super.initState();
    _rebuildCachedRows();
    _attachController(widget.controller);
  }

  @override
  void didUpdateWidget(covariant DiffViewerPane oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      _detachController(oldWidget.controller);
      _attachController(widget.controller);
    }
    if (oldWidget.textDiff != widget.textDiff ||
        oldWidget.layout != widget.layout ||
        oldWidget.showFullFile != widget.showFullFile) {
      if (oldWidget.item?.key != widget.item?.key) {
        _activeHunkIndex = -1;
      }
      _rebuildCachedRows();
    }
    if (oldWidget.item?.key != widget.item?.key) {
      if (_verticalController.hasClients) {
        _verticalController.jumpTo(0);
      }
      if (_horizontalController.hasClients) {
        _horizontalController.jumpTo(0);
      }
    } else if (oldWidget.wordWrap != widget.wordWrap ||
        oldWidget.layout != widget.layout) {
      if (_horizontalController.hasClients) {
        _horizontalController.jumpTo(0);
      }
    }
  }

  @override
  void dispose() {
    _detachController(widget.controller);
    _verticalController.dispose();
    _horizontalController.dispose();
    _searchController.dispose();
    _searchFocusNode.dispose();
    super.dispose();
  }

  bool _nextHunk() {
    if (_hunkRowIndices.isEmpty) return false;
    setState(() {
      _activeHunkIndex = _activeHunkIndex < 0
          ? 0
          : (_activeHunkIndex + 1) % _hunkRowIndices.length;
      _syncControllerState();
    });
    _scrollToRowIndex(_hunkRowIndices[_activeHunkIndex], _activeRows.length);
    return true;
  }

  bool _previousHunk() {
    if (_hunkRowIndices.isEmpty) return false;
    setState(() {
      _activeHunkIndex = _activeHunkIndex <= 0
          ? _hunkRowIndices.length - 1
          : _activeHunkIndex - 1;
      _syncControllerState();
    });
    _scrollToRowIndex(_hunkRowIndices[_activeHunkIndex], _activeRows.length);
    return true;
  }

  void _openSearch() {
    if (!mounted) return;
    setState(() {
      _searchOpen = true;
      _recomputeSearchMatches(scrollToFirst: false);
      _syncControllerState();
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _searchOpen) {
        _searchFocusNode.requestFocus();
      }
    });
  }

  void _closeSearch() {
    if (!_searchOpen) return;
    setState(() {
      _searchOpen = false;
      _matchRowIndices = const [];
      _activeMatchIndex = -1;
      _syncControllerState();
    });
  }

  KeyEventResult _handleSearchKeyEvent(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    if (event.logicalKey == LogicalKeyboardKey.escape) {
      if (event is KeyDownEvent) {
        _closeSearch();
      }
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.enter ||
        event.logicalKey == LogicalKeyboardKey.numpadEnter) {
      if (HardwareKeyboard.instance.isShiftPressed) {
        _previousMatch();
      } else {
        _nextMatch();
      }
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  void _recomputeSearchMatches({required bool scrollToFirst}) {
    final q = _searchQuery.trim().toLowerCase();
    if (!_searchOpen || q.isEmpty) {
      _matchRowIndices = const [];
      _activeMatchIndex = -1;
      _syncControllerState();
      return;
    }
    final rows = _activeRows;
    final matches = <int>[];
    for (var i = 0; i < rows.length; i++) {
      final row = rows[i];
      if (row.hunkHeader != null) {
        if (row.hunkHeader!.toLowerCase().contains(q)) {
          matches.add(i);
        }
      } else if (row.unifiedLine != null) {
        if (row.unifiedLine!.text.toLowerCase().contains(q)) {
          matches.add(i);
        }
      } else if (row.splitRow != null) {
        final leftText = row.splitRow!.left?.text ?? '';
        final rightText = row.splitRow!.right?.text ?? '';
        if (leftText.toLowerCase().contains(q) ||
            rightText.toLowerCase().contains(q)) {
          matches.add(i);
        }
      }
    }
    _matchRowIndices = matches;
    if (matches.isEmpty) {
      _activeMatchIndex = -1;
    } else if (scrollToFirst || _activeMatchIndex < 0) {
      _activeMatchIndex = 0;
      if (scrollToFirst) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && _matchRowIndices.isNotEmpty) {
            _scrollToRowIndex(_matchRowIndices.first, _activeRows.length);
          }
        });
      }
    } else if (_activeMatchIndex >= matches.length) {
      _activeMatchIndex = 0;
    }
    _syncControllerState();
  }

  void _nextMatch() {
    if (_matchRowIndices.isEmpty) return;
    setState(() {
      _activeMatchIndex = (_activeMatchIndex + 1) % _matchRowIndices.length;
      _syncControllerState();
    });
    _scrollToRowIndex(
      _matchRowIndices[_activeMatchIndex],
      _activeRows.length,
    );
  }

  void _previousMatch() {
    if (_matchRowIndices.isEmpty) return;
    setState(() {
      _activeMatchIndex = _activeMatchIndex <= 0
          ? _matchRowIndices.length - 1
          : _activeMatchIndex - 1;
      _syncControllerState();
    });
    _scrollToRowIndex(
      _matchRowIndices[_activeMatchIndex],
      _activeRows.length,
    );
  }

  void _scrollToRowIndex(int rowIndex, int totalRows) {
    if (!_verticalController.hasClients || totalRows <= 0) return;
    final maxExtent = _verticalController.position.maxScrollExtent;
    if (maxExtent <= 0) return;
    final clampedIdx = rowIndex.clamp(0, totalRows - 1);
    final double target;
    if (!widget.wordWrap) {
      target = (clampedIdx * 22.0).clamp(0.0, maxExtent);
    } else {
      target = totalRows <= 1
          ? 0.0
          : ((clampedIdx / (totalRows - 1)) * maxExtent).clamp(0.0, maxExtent);
    }
    _verticalController.jumpTo(target);
  }

  Future<void> _copyPatch(FileDiffItem item, TextDiffResult result) async {
    final patch = LineDiffEngine.toUnifiedPatch(
      displayPath: item.displayPath,
      result: result,
    );
    await Clipboard.setData(ClipboardData(text: patch));
    if (!mounted) return;
    showHubNotice(
      context,
      message: tr('已复制 Diff 补丁到剪贴板', 'Copied diff patch to clipboard'),
      ok: true,
    );
  }

  Future<void> _openContainingDir(String filePath) async {
    try {
      await DirectoryOpener.open(p.dirname(filePath));
    } catch (error) {
      if (!mounted) return;
      showHubNotice(
        context,
        message: tr('打开目录失败：$error', 'Failed to open directory: $error'),
        ok: false,
      );
    }
  }

  Future<void> _confirmAndRestore(FileDiffItem item) async {
    final actionVerb = item.status == FileChangeStatus.added
        ? tr('删除本地新增文件', 'delete the added local file')
        : tr('用基准版本覆盖当前文件', 'overwrite the current file with baseline');
    final confirmed =
        await showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: Text(tr('确认还原此文件？', 'Restore this file?')),
            content: Text(
              tr(
                '确定要$actionVerb吗？\n\n${item.displayPath}',
                'Are you sure you want to $actionVerb?\n\n${item.displayPath}',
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
                child: Text(tr('确认还原', 'Restore')),
              ),
            ],
          ),
        ) ??
        false;
    if (!confirmed || !mounted) return;
    await widget.onRestoreFile(item);
  }

  @override
  Widget build(BuildContext context) {
    final item = widget.item;
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;

    if (item == null) {
      return Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(12),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.difference_outlined,
                size: 36,
                color: scheme.onSurfaceVariant.withValues(alpha: 0.45),
              ),
              const SizedBox(height: 10),
              Text(
                tr('从左侧选择一个文件查看改动详情', 'Select a file from the left to inspect diff'),
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
                textAlign: TextAlign.center,
              ),
            ],
          ),
        ),
      );
    }

    final diff = widget.textDiff;
    final semantic = AppSemanticColors.of(context);

    return Container(
      color: semantic.cardBg,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final maxHeight = constraints.maxHeight;
          if (maxHeight.isFinite && maxHeight < 200) {
            return SingleChildScrollView(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                mainAxisSize: MainAxisSize.min,
                children: [
                  _buildHeaderBar(context, item, diff, compact: true),
                  const Divider(),
                  SizedBox(
                    height: math.max(140.0, maxHeight),
                    child: _buildBody(context, item, diff),
                  ),
                ],
              ),
            );
          }
          if (maxHeight.isFinite && maxHeight < 320) {
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                ConstrainedBox(
                  constraints: BoxConstraints(maxHeight: maxHeight * 0.45),
                  child: SingleChildScrollView(
                    child: _buildHeaderBar(context, item, diff, compact: true),
                  ),
                ),
                const Divider(),
                Expanded(child: _buildBody(context, item, diff)),
              ],
            );
          }
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _buildHeaderBar(context, item, diff),
              const Divider(),
              Expanded(child: _buildBody(context, item, diff)),
            ],
          );
        },
      ),
    );
  }

  Widget _buildHeaderBar(
    BuildContext context,
    FileDiffItem item,
    TextDiffResult? diff, {
    bool compact = false,
  }) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final semantic = AppSemanticColors.of(context);
    final (badgeBg, badgeFg) = switch (item.status) {
      FileChangeStatus.added => (
        semantic.successContainer,
        semantic.onSuccessContainer,
      ),
      FileChangeStatus.modified => (
        semantic.warningContainer,
        semantic.onWarningContainer,
      ),
      FileChangeStatus.deleted => (
        scheme.errorContainer,
        scheme.onErrorContainer,
      ),
    };
    final localPath = item.localAbsolutePath;

    return Padding(
      padding: compact
          ? const EdgeInsets.fromLTRB(12, 6, 12, 6)
          : const EdgeInsets.fromLTRB(14, 10, 14, 10),
      child: LayoutBuilder(
        builder: (context, constraints) {
          return Wrap(
            spacing: 10,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            alignment: WrapAlignment.spaceBetween,
            children: [
              Wrap(
                spacing: 8,
                runSpacing: 6,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 7,
                      vertical: 2,
                    ),
                    decoration: BoxDecoration(
                      color: badgeBg,
                      borderRadius: BorderRadius.circular(AppRadius.xs),
                    ),
                    child: Text(
                      '${item.status.code} · ${item.status.label}',
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: badgeFg,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 7,
                      vertical: 2,
                    ),
                    decoration: BoxDecoration(
                      color: semantic.subtleBg,
                      borderRadius: BorderRadius.circular(AppRadius.xs),
                    ),
                    child: Text(
                      item.section.label,
                      style: theme.textTheme.labelSmall,
                    ),
                  ),
                  ConstrainedBox(
                    constraints: BoxConstraints(
                      maxWidth: math.max(120, constraints.maxWidth - 20),
                    ),
                    child: SelectableText(
                      item.displayPath,
                      style: theme.textTheme.titleSmall,
                    ),
                  ),
                  if (diff != null && diff.hasChanges) ...[
                    Text(
                      '+${diff.addedLines}',
                      style: AppTypography.tabularFigures(
                        theme.textTheme.labelMedium!,
                      ).copyWith(
                        color: semantic.success,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    Text(
                      '-${diff.removedLines}',
                      style: AppTypography.tabularFigures(
                        theme.textTheme.labelMedium!,
                      ).copyWith(
                        color: scheme.error,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ],
                ],
              ),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  SegmentedButton<DiffViewLayout>(
                    showSelectedIcon: false,
                    segments: [
                      ButtonSegment(
                        value: DiffViewLayout.unified,
                        label: Text(tr('统一', 'Unified')),
                      ),
                      ButtonSegment(
                        value: DiffViewLayout.split,
                        label: Text(tr('双栏', 'Split')),
                      ),
                    ],
                    selected: {widget.layout},
                    onSelectionChanged: (set) =>
                        widget.onLayoutChanged(set.first),
                  ),
                  FilterChip(
                    selected: widget.showFullFile,
                    showCheckmark: false,
                    visualDensity: VisualDensity.compact,
                    avatar: Icon(
                      widget.showFullFile
                          ? Icons.unfold_less
                          : Icons.unfold_more,
                      size: 15,
                    ),
                    label: Text(
                      widget.showFullFile
                          ? tr('全文', 'Full')
                          : tr('仅改动', 'Hunks'),
                    ),
                    onSelected: widget.onShowFullFileChanged,
                  ),
                  FilterChip(
                    selected: widget.wordWrap,
                    showCheckmark: false,
                    visualDensity: VisualDensity.compact,
                    avatar: const Icon(Icons.wrap_text, size: 15),
                    label: Text(tr('自动换行', 'Wrap')),
                    onSelected: widget.onWordWrapChanged,
                  ),
                  FilterChip(
                    selected: widget.maskSecrets,
                    showCheckmark: false,
                    visualDensity: VisualDensity.compact,
                    avatar: Icon(
                      widget.maskSecrets
                          ? Icons.visibility_off_outlined
                          : Icons.visibility_outlined,
                      size: 15,
                    ),
                    label: Text(tr('脱敏', 'Mask')),
                    onSelected: widget.onMaskSecretsChanged,
                  ),
                  if (diff != null && diff.hasChanges) ...[
                    IconButton(
                      tooltip: tr(
                        '在 Diff 中搜索 (Ctrl+F)',
                        'Search in diff (Ctrl+F)',
                      ),
                      onPressed: _searchOpen ? _closeSearch : _openSearch,
                      icon: Icon(
                        Icons.find_in_page_outlined,
                        size: 17,
                        color: _searchOpen ? scheme.primary : null,
                      ),
                    ),
                    IconButton(
                      tooltip: tr('复制 Diff 补丁', 'Copy diff patch'),
                      onPressed: () => _copyPatch(item, diff),
                      icon: const Icon(Icons.copy_all_outlined, size: 17),
                    ),
                  ] else if (diff != null)
                    IconButton(
                      tooltip: tr('复制 Diff 补丁', 'Copy diff patch'),
                      onPressed: () => _copyPatch(item, diff),
                      icon: const Icon(Icons.copy_all_outlined, size: 17),
                    ),
                  if (localPath != null)
                    IconButton(
                      tooltip: tr('打开所在目录', 'Open containing folder'),
                      onPressed: () => _openContainingDir(localPath),
                      icon: const Icon(Icons.folder_open_outlined, size: 17),
                    ),
                  if (item.canRestoreFromBefore)
                    OutlinedButton.icon(
                      onPressed: () => _confirmAndRestore(item),
                      icon: const Icon(Icons.restore_outlined, size: 15),
                      label: Text(tr('还原此文件', 'Restore')),
                    ),
                ],
              ),
            ],
          );
        },
      ),
    );
  }

  String _shortSha(String hex) =>
      hex.length <= 12 ? hex : hex.substring(0, 12);

  Widget _buildBody(
    BuildContext context,
    FileDiffItem item,
    TextDiffResult? diff,
  ) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;

    if (widget.loadingDiff) {
      return const Center(child: CircularProgressIndicator());
    }

    if (item.isBinary) {
      return _NoticeCard(
        icon: Icons.insert_drive_file_outlined,
        title: tr('二进制文件，无法显示文本 Diff', 'Binary file — text diff unavailable'),
        lines: [
          if (item.before != null)
            tr(
              '变更前：${item.before!.sizeBytes} B · SHA-256 ${_shortSha(item.before!.sha256Hex)}',
              'Before: ${item.before!.sizeBytes} B · SHA-256 ${_shortSha(item.before!.sha256Hex)}',
            ),
          if (item.after != null)
            tr(
              '变更后：${item.after!.sizeBytes} B · SHA-256 ${_shortSha(item.after!.sha256Hex)}',
              'After: ${item.after!.sizeBytes} B · SHA-256 ${_shortSha(item.after!.sha256Hex)}',
            ),
        ],
      );
    }

    if (item.isTooLarge) {
      final size = item.after?.sizeBytes ?? item.before?.sizeBytes ?? 0;
      return _NoticeCard(
        icon: Icons.description_outlined,
        title: tr('文件体积较大，已跳过逐行 Diff', 'Large file — line diff skipped'),
        lines: [
          tr(
            '当前文件大小为 ${(size / 1024).toStringAsFixed(1)} KB（上限 512 KB）。',
            'File size is ${(size / 1024).toStringAsFixed(1)} KB (limit 512 KB).',
          ),
        ],
      );
    }

    if (diff == null) {
      return _NoticeCard(
        icon: Icons.info_outline,
        title: tr('无法生成文本对比', 'Could not render text diff'),
        lines: [
          tr(
            '该文件可能包含非文本内容。',
            'The file may contain non-text bytes.',
          ),
        ],
      );
    }

    if (diff.onlyLineEndingChanged) {
      return _NoticeCard(
        icon: Icons.swap_vert,
        title: tr('仅换行符变化（CRLF ↔ LF）', 'Only line endings changed (CRLF ↔ LF)'),
        lines: [
          tr(
            '文本内容本身完全一致，仅行尾序列不同。',
            'Text content is identical; only line ending sequences differ.',
          ),
        ],
      );
    }

    if (diff.onlyTrailingNewlineChanged) {
      return _NoticeCard(
        icon: Icons.keyboard_return,
        title: tr('仅文件末尾换行符变化', 'Only trailing newline changed'),
        lines: [
          tr(
            '各行文本内容完全一致，仅文件末尾是否带换行符不同。',
            'All line contents are identical; only the trailing newline differs.',
          ),
        ],
      );
    }

    if (!diff.hasChanges) {
      return _NoticeCard(
        icon: Icons.check_circle_outline,
        title: widget.maskSecrets
            ? tr('脱敏或规范化后无差异', 'No visible differences after masking')
            : tr('文本内容无可见差异', 'No visible text differences'),
        lines: [
          widget.maskSecrets
              ? tr(
                  '原始文件字节有差异，但仅涉及当前已开启的敏感值脱敏区域。',
                  'Raw bytes differ only inside masked secret fields.',
                )
              : tr(
                  '文件内容经解码后未检出增删改行。',
                  'No added or removed lines were found after text decoding.',
                ),
        ],
      );
    }

    final semantic = AppSemanticColors.of(context);
    final addBg = semantic.diffAddBg;
    final addGutterBg = semantic.diffAddGutterBg;
    final addText = semantic.diffAddText;

    final delBg = semantic.diffDelBg;
    final delGutterBg = semantic.diffDelGutterBg;
    final delText = semantic.diffDelText;

    final hunkBg = semantic.diffHunkBg;
    final hunkText = semantic.diffHunkText;

    final codeStyle = AppTypography.monoOf(
      context,
      fontSize: 12,
      height: 1.45,
      color: scheme.onSurface,
    );
    final lineNoStyle = AppTypography.monoOf(
      context,
      fontSize: 11,
      height: 1.45,
      color: semantic.diffLineNumber,
    );

    final unifiedRows = _cachedUnifiedRows;
    final splitRows = _cachedSplitRows;
    final activeHunkRowIdx =
        _activeHunkIndex >= 0 && _activeHunkIndex < _hunkRowIndices.length
        ? _hunkRowIndices[_activeHunkIndex]
        : -1;
    final activeMatchRowIdx =
        _activeMatchIndex >= 0 && _activeMatchIndex < _matchRowIndices.length
        ? _matchRowIndices[_activeMatchIndex]
        : -1;
    final activeQuery = _searchOpen ? _searchQuery.trim() : '';

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_searchOpen) _buildSearchBar(context, scheme, semantic),
        if (diff.truncated)
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            color: semantic.warningContainer,
            child: Text(
              tr(
                '提示：文件改动跨度较大，已启用简化块对比以保证界面流畅。',
                'Note: Large diff distance; simplified block diff is shown for responsiveness.',
              ),
              style: theme.textTheme.labelSmall?.copyWith(
                color: semantic.onWarningContainer,
              ),
            ),
          ),
        Expanded(
          child: LayoutBuilder(
            builder: (context, constraints) {
              if (widget.layout == DiffViewLayout.unified) {
                Widget buildUnifiedItem(BuildContext context, int index) {
                  final entry = unifiedRows[index];
                  if (entry.hunkHeader != null) {
                    final isActiveHunk = index == activeHunkRowIdx;
                    return Container(
                      padding: EdgeInsets.fromLTRB(
                        isActiveHunk ? 9 : 12,
                        4,
                        12,
                        4,
                      ),
                      decoration: BoxDecoration(
                        color: hunkBg,
                        border: isActiveHunk
                            ? Border(
                                left: BorderSide(
                                  width: 3,
                                  color: scheme.primary,
                                ),
                              )
                            : null,
                      ),
                      child: _buildCodeText(
                        entry.hunkHeader!,
                        style: codeStyle.copyWith(
                          fontSize: 11,
                          color: hunkText,
                          fontWeight: FontWeight.w600,
                        ),
                        softWrap: widget.wordWrap,
                        query: activeQuery,
                        isActiveMatchRow: index == activeMatchRowIdx,
                        semantic: semantic,
                        scheme: scheme,
                      ),
                    );
                  }
                  return _buildUnifiedLine(
                    line: entry.unifiedLine!,
                    wordWrap: widget.wordWrap,
                    codeStyle: codeStyle,
                    lineNoStyle: lineNoStyle,
                    fallbackTextColor: scheme.onSurface,
                    addBg: addBg,
                    addGutterBg: addGutterBg,
                    addText: addText,
                    delBg: delBg,
                    delGutterBg: delGutterBg,
                    delText: delText,
                    searchQuery: activeQuery,
                    isActiveMatchRow: index == activeMatchRowIdx,
                    semantic: semantic,
                    scheme: scheme,
                  );
                }

                if (widget.wordWrap) {
                  return _buildWrappedScrollArea(
                    itemCount: unifiedRows.length,
                    itemBuilder: buildUnifiedItem,
                  );
                }

                final maxCols = _cachedUnifiedMaxCols;
                final canvasWidth = math.max(
                  constraints.maxWidth,
                  148.0 + maxCols * 8.2,
                );
                return _buildHorizontalScrollArea(
                  constraints: constraints,
                  canvasWidth: canvasWidth,
                  itemCount: unifiedRows.length,
                  itemBuilder: buildUnifiedItem,
                );
              }

              final emptyBg = semantic.diffEmptyBg;
              final hairline = semantic.hairline;

              if (widget.wordWrap) {
                return _buildWrappedScrollArea(
                  itemCount: splitRows.length,
                  itemBuilder: (context, index) {
                    final entry = splitRows[index];
                    if (entry.hunkHeader != null) {
                      final isActiveHunk = index == activeHunkRowIdx;
                      return Container(
                        padding: EdgeInsets.fromLTRB(
                          isActiveHunk ? 9 : 12,
                          4,
                          12,
                          4,
                        ),
                        decoration: BoxDecoration(
                          color: hunkBg,
                          border: isActiveHunk
                              ? Border(
                                  left: BorderSide(
                                    width: 3,
                                    color: scheme.primary,
                                  ),
                                )
                              : null,
                        ),
                        child: _buildCodeText(
                          entry.hunkHeader!,
                          style: codeStyle.copyWith(
                            fontSize: 11,
                            color: hunkText,
                            fontWeight: FontWeight.w600,
                          ),
                          softWrap: true,
                          query: activeQuery,
                          isActiveMatchRow: index == activeMatchRowIdx,
                          semantic: semantic,
                          scheme: scheme,
                        ),
                      );
                    }
                    final row = entry.splitRow!;
                    final leftBg = row.left == null
                        ? emptyBg
                        : (row.left!.kind == DiffLineKind.removed
                              ? delBg
                              : null);
                    final leftGutterBg = row.left?.kind == DiffLineKind.removed
                        ? delGutterBg
                        : null;
                    final rightBg = row.right == null
                        ? emptyBg
                        : (row.right!.kind == DiffLineKind.added
                              ? addBg
                              : null);
                    final rightGutterBg = row.right?.kind == DiffLineKind.added
                        ? addGutterBg
                        : null;
                    return ConstrainedBox(
                      constraints: const BoxConstraints(minHeight: 22),
                      child: Stack(
                        children: [
                          Positioned.fill(
                            child: Row(
                              children: [
                                Expanded(
                                  child: _SplitRowBackdrop(
                                    bg: leftBg,
                                    gutterBg: leftGutterBg,
                                  ),
                                ),
                                Container(width: 1, color: hairline),
                                Expanded(
                                  child: _SplitRowBackdrop(
                                    bg: rightBg,
                                    gutterBg: rightGutterBg,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Expanded(
                                child: _buildSplitCell(
                                  line: row.left,
                                  isLeft: true,
                                  wordWrap: true,
                                  codeStyle: codeStyle,
                                  lineNoStyle: lineNoStyle,
                                  bg: null,
                                  gutterBg: null,
                                  textColor:
                                      row.left?.kind == DiffLineKind.removed
                                      ? delText
                                      : scheme.onSurface,
                                  searchQuery: activeQuery,
                                  isActiveMatchRow: index == activeMatchRowIdx,
                                  semantic: semantic,
                                  scheme: scheme,
                                ),
                              ),
                              const SizedBox(width: 1),
                              Expanded(
                                child: _buildSplitCell(
                                  line: row.right,
                                  isLeft: false,
                                  wordWrap: true,
                                  codeStyle: codeStyle,
                                  lineNoStyle: lineNoStyle,
                                  bg: null,
                                  gutterBg: null,
                                  textColor:
                                      row.right?.kind == DiffLineKind.added
                                      ? addText
                                      : scheme.onSurface,
                                  searchQuery: activeQuery,
                                  isActiveMatchRow: index == activeMatchRowIdx,
                                  semantic: semantic,
                                  scheme: scheme,
                                ),
                              ),
                            ],
                          ),
                        ],
                      ),
                    );
                  },
                );
              }

              final maxSideCols = _cachedSplitMaxCols;
              final colWidth = math.max(
                (constraints.maxWidth - 1) / 2,
                76.0 + maxSideCols * 8.2,
              );
              final canvasWidth = colWidth * 2 + 1;

              return _buildHorizontalScrollArea(
                constraints: constraints,
                canvasWidth: canvasWidth,
                itemCount: splitRows.length,
                itemBuilder: (context, index) {
                  final entry = splitRows[index];
                  if (entry.hunkHeader != null) {
                    final isActiveHunk = index == activeHunkRowIdx;
                    return Container(
                      width: canvasWidth,
                      padding: EdgeInsets.fromLTRB(
                        isActiveHunk ? 9 : 12,
                        4,
                        12,
                        4,
                      ),
                      decoration: BoxDecoration(
                        color: hunkBg,
                        border: isActiveHunk
                            ? Border(
                                left: BorderSide(
                                  width: 3,
                                  color: scheme.primary,
                                ),
                              )
                            : null,
                      ),
                      child: _buildCodeText(
                        entry.hunkHeader!,
                        style: codeStyle.copyWith(
                          fontSize: 11,
                          color: hunkText,
                          fontWeight: FontWeight.w600,
                        ),
                        softWrap: false,
                        query: activeQuery,
                        isActiveMatchRow: index == activeMatchRowIdx,
                        semantic: semantic,
                        scheme: scheme,
                      ),
                    );
                  }
                  final row = entry.splitRow!;
                  return SizedBox(
                    height: 22,
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        SizedBox(
                          width: colWidth,
                          child: _buildSplitCell(
                            line: row.left,
                            isLeft: true,
                            wordWrap: false,
                            codeStyle: codeStyle,
                            lineNoStyle: lineNoStyle,
                            bg: row.left == null
                                ? emptyBg
                                : (row.left!.kind == DiffLineKind.removed
                                      ? delBg
                                      : null),
                            gutterBg: row.left?.kind == DiffLineKind.removed
                                ? delGutterBg
                                : null,
                            textColor: row.left?.kind == DiffLineKind.removed
                                ? delText
                                : scheme.onSurface,
                            searchQuery: activeQuery,
                            isActiveMatchRow: index == activeMatchRowIdx,
                            semantic: semantic,
                            scheme: scheme,
                          ),
                        ),
                        Container(width: 1, color: hairline),
                        SizedBox(
                          width: colWidth,
                          child: _buildSplitCell(
                            line: row.right,
                            isLeft: false,
                            wordWrap: false,
                            codeStyle: codeStyle,
                            lineNoStyle: lineNoStyle,
                            bg: row.right == null
                                ? emptyBg
                                : (row.right!.kind == DiffLineKind.added
                                      ? addBg
                                      : null),
                            gutterBg: row.right?.kind == DiffLineKind.added
                                ? addGutterBg
                                : null,
                            textColor: row.right?.kind == DiffLineKind.added
                                ? addText
                                : scheme.onSurface,
                            searchQuery: activeQuery,
                            isActiveMatchRow: index == activeMatchRowIdx,
                            semantic: semantic,
                            scheme: scheme,
                          ),
                        ),
                      ],
                    ),
                  );
                },
              );
            },
          ),
        ),
      ],
    );
  }

  Widget _buildWrappedScrollArea({
    required int itemCount,
    required IndexedWidgetBuilder itemBuilder,
  }) {
    return SelectionArea(
      child: Scrollbar(
        controller: _verticalController,
        thumbVisibility: true,
        child: ListView.builder(
          controller: _verticalController,
          itemCount: itemCount,
          itemBuilder: itemBuilder,
        ),
      ),
    );
  }

  Widget _buildHorizontalScrollArea({
    required BoxConstraints constraints,
    required double canvasWidth,
    required int itemCount,
    required IndexedWidgetBuilder itemBuilder,
  }) {
    return SelectionArea(
      child: Scrollbar(
        controller: _horizontalController,
        thumbVisibility: true,
        notificationPredicate: (n) => n.metrics.axis == Axis.horizontal,
        child: SingleChildScrollView(
          controller: _horizontalController,
          scrollDirection: Axis.horizontal,
          child: SizedBox(
            width: canvasWidth,
            height: constraints.maxHeight,
            child: Scrollbar(
              controller: _verticalController,
              thumbVisibility: true,
              notificationPredicate: (n) => n.metrics.axis == Axis.vertical,
              child: ListView.builder(
                controller: _verticalController,
                itemCount: itemCount,
                itemBuilder: itemBuilder,
              ),
            ),
          ),
        ),
      ),
    );
  }

  List<_RenderItem> _buildUnifiedRenderItems(
    TextDiffResult diff, {
    required bool showFullFile,
  }) {
    final out = <_RenderItem>[];
    if (showFullFile) {
      for (final line in diff.allLines) {
        out.add(_RenderItem.unified(line));
      }
      return out;
    }
    for (final hunk in diff.hunks) {
      out.add(_RenderItem.header(hunk.header));
      for (final line in hunk.lines) {
        out.add(_RenderItem.unified(line));
      }
    }
    return out;
  }

  List<_RenderItem> _buildSplitRenderItems(
    TextDiffResult diff, {
    required bool showFullFile,
  }) {
    final out = <_RenderItem>[];
    if (showFullFile) {
      for (final row in LineDiffEngine.buildSplitRows(diff.allLines)) {
        out.add(_RenderItem.split(row));
      }
      return out;
    }
    for (final hunk in diff.hunks) {
      out.add(_RenderItem.header(hunk.header));
      for (final row in LineDiffEngine.buildSplitRows(hunk.lines)) {
        out.add(_RenderItem.split(row));
      }
    }
    return out;
  }

  int _visualColumns(String text) {
    var cols = 0;
    for (final unit in text.codeUnits) {
      cols += unit > 0x7F ? 2 : 1;
    }
    return cols;
  }

  int _maxVisualColsInRenderItems(List<_RenderItem> items) {
    var maxCols = 40;
    for (final item in items) {
      final text = item.unifiedLine?.text ?? item.hunkHeader ?? '';
      final cols = _visualColumns(text);
      if (cols > maxCols) maxCols = cols;
    }
    return maxCols;
  }

  int _maxSplitSideVisualCols(List<_RenderItem> items) {
    var maxCols = 30;
    for (final item in items) {
      final row = item.splitRow;
      if (row == null) continue;
      final leftCols = row.left == null ? 0 : _visualColumns(row.left!.text);
      final rightCols = row.right == null ? 0 : _visualColumns(row.right!.text);
      if (leftCols > maxCols) maxCols = leftCols;
      if (rightCols > maxCols) maxCols = rightCols;
    }
    return maxCols;
  }

  Widget _buildSearchBar(
    BuildContext context,
    ColorScheme scheme,
    AppSemanticColors semantic,
  ) {
    final theme = Theme.of(context);
    final matchLabel = _matchRowIndices.isEmpty
        ? '0 / 0'
        : '${_activeMatchIndex + 1} / ${_matchRowIndices.length}';
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      decoration: BoxDecoration(
        color: semantic.subtleBg,
        border: Border(bottom: BorderSide(color: semantic.hairline)),
      ),
      child: Row(
        children: [
          const Icon(Icons.search, size: 16),
          const SizedBox(width: 8),
          Expanded(
            child: TextField(
              controller: _searchController,
              focusNode: _searchFocusNode,
              onChanged: (value) {
                setState(() {
                  _searchQuery = value;
                  _recomputeSearchMatches(scrollToFirst: true);
                });
              },
              decoration: InputDecoration(
                isDense: true,
                hintText: tr('在当前 Diff 中查找…', 'Find in diff…'),
                contentPadding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 7,
                ),
              ),
              style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurface),
            ),
          ),
          const SizedBox(width: 8),
          Text(
            matchLabel,
            style: AppTypography.tabularFigures(
              theme.textTheme.labelSmall!,
            ),
          ),
          const SizedBox(width: 4),
          IconButton(
            tooltip: tr('上一个匹配', 'Previous match'),
            visualDensity: VisualDensity.compact,
            onPressed: _matchRowIndices.isEmpty ? null : _previousMatch,
            icon: const Icon(Icons.keyboard_arrow_up, size: 18),
          ),
          IconButton(
            tooltip: tr('下一个匹配', 'Next match'),
            visualDensity: VisualDensity.compact,
            onPressed: _matchRowIndices.isEmpty ? null : _nextMatch,
            icon: const Icon(Icons.keyboard_arrow_down, size: 18),
          ),
          IconButton(
            tooltip: tr('关闭搜索', 'Close search'),
            visualDensity: VisualDensity.compact,
            onPressed: _closeSearch,
            icon: const Icon(Icons.close, size: 16),
          ),
        ],
      ),
    );
  }

  Widget _buildCodeText(
    String text, {
    required TextStyle style,
    required bool softWrap,
    required String query,
    required bool isActiveMatchRow,
    required AppSemanticColors semantic,
    required ColorScheme scheme,
  }) {
    if (query.isEmpty) {
      return Text(text, style: style, softWrap: softWrap);
    }
    final lowerText = text.toLowerCase();
    final lowerQuery = query.toLowerCase();
    if (!lowerText.contains(lowerQuery)) {
      return Text(text, style: style, softWrap: softWrap);
    }
    final spans = <TextSpan>[];
    var start = 0;
    final highlightBg = isActiveMatchRow
        ? scheme.primaryContainer
        : semantic.warningContainer;
    final highlightFg = isActiveMatchRow
        ? scheme.onPrimaryContainer
        : semantic.onWarningContainer;
    while (start < text.length) {
      final idx = lowerText.indexOf(lowerQuery, start);
      if (idx < 0) {
        spans.add(TextSpan(text: text.substring(start)));
        break;
      }
      if (idx > start) {
        spans.add(TextSpan(text: text.substring(start, idx)));
      }
      spans.add(
        TextSpan(
          text: text.substring(idx, idx + query.length),
          style: style.copyWith(
            backgroundColor: highlightBg,
            color: highlightFg,
            fontWeight: FontWeight.w700,
          ),
        ),
      );
      start = idx + query.length;
    }
    return Text.rich(
      TextSpan(style: style, children: spans),
      softWrap: softWrap,
    );
  }

  Widget _buildUnifiedLine({
    required DiffLine line,
    required bool wordWrap,
    required TextStyle codeStyle,
    required TextStyle lineNoStyle,
    required Color fallbackTextColor,
    required Color addBg,
    required Color addGutterBg,
    required Color addText,
    required Color delBg,
    required Color delGutterBg,
    required Color delText,
    required String searchQuery,
    required bool isActiveMatchRow,
    required AppSemanticColors semantic,
    required ColorScheme scheme,
  }) {
    final Color? bg;
    final Color? gutterBg;
    final Color textColor;
    final String marker;

    switch (line.kind) {
      case DiffLineKind.added:
        bg = addBg;
        gutterBg = addGutterBg;
        textColor = addText;
        marker = '+';
      case DiffLineKind.removed:
        bg = delBg;
        gutterBg = delGutterBg;
        textColor = delText;
        marker = '-';
      case DiffLineKind.context:
        bg = null;
        gutterBg = null;
        textColor = codeStyle.color ?? fallbackTextColor;
        marker = ' ';
    }

    final effectiveBg = isActiveMatchRow && bg == null
        ? semantic.warningContainer.withValues(alpha: 0.45)
        : bg;

    final gutterRow = Row(
      crossAxisAlignment: wordWrap
          ? CrossAxisAlignment.start
          : CrossAxisAlignment.center,
      children: [
        SizedBox(
          width: 34,
          child: Text(
            line.oldLineNumber?.toString() ?? '',
            textAlign: TextAlign.right,
            style: lineNoStyle,
          ),
        ),
        const SizedBox(width: 8),
        SizedBox(
          width: 34,
          child: Text(
            line.newLineNumber?.toString() ?? '',
            textAlign: TextAlign.right,
            style: lineNoStyle,
          ),
        ),
      ],
    );

    final markerText = Text(
      marker,
      textAlign: TextAlign.center,
      style: codeStyle.copyWith(color: textColor, fontWeight: FontWeight.w700),
    );

    final codeText = _buildCodeText(
      line.text.isEmpty ? ' ' : line.text,
      style: codeStyle.copyWith(color: textColor),
      softWrap: wordWrap,
      query: searchQuery,
      isActiveMatchRow: isActiveMatchRow,
      semantic: semantic,
      scheme: scheme,
    );

    if (wordWrap) {
      final content = Stack(
        children: [
          if (gutterBg != null)
            Positioned(
              left: 0,
              top: 0,
              bottom: 0,
              width: 88,
              child: ColoredBox(color: gutterBg),
            ),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Container(
                width: 88,
                padding: const EdgeInsets.fromLTRB(6, 3, 6, 2),
                alignment: Alignment.topRight,
                child: gutterRow,
              ),
              Container(
                width: 22,
                padding: const EdgeInsets.symmetric(vertical: 2),
                alignment: Alignment.topCenter,
                child: markerText,
              ),
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(2, 2, 16, 2),
                  child: codeText,
                ),
              ),
            ],
          ),
        ],
      );
      return ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 22),
        child: effectiveBg == null
            ? content
            : ColoredBox(color: effectiveBg, child: content),
      );
    }

    return Container(
      height: 22,
      color: effectiveBg,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Container(
            width: 88,
            height: 22,
            padding: const EdgeInsets.symmetric(horizontal: 6),
            color: gutterBg,
            child: gutterRow,
          ),
          SizedBox(width: 22, child: markerText),
          Expanded(
            child: Padding(
              padding: const EdgeInsets.only(left: 2, right: 16),
              child: codeText,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildSplitCell({
    required DiffLine? line,
    required bool isLeft,
    required bool wordWrap,
    required TextStyle codeStyle,
    required TextStyle lineNoStyle,
    required Color? bg,
    required Color? gutterBg,
    required Color textColor,
    required String searchQuery,
    required bool isActiveMatchRow,
    required AppSemanticColors semantic,
    required ColorScheme scheme,
  }) {
    final lineNumber = isLeft ? line?.oldLineNumber : line?.newLineNumber;
    final lineNoText = Text(
      lineNumber?.toString() ?? '',
      textAlign: TextAlign.right,
      style: lineNoStyle,
    );
    final codeText = line == null
        ? Text(
            '',
            style: codeStyle.copyWith(color: textColor),
            softWrap: wordWrap,
          )
        : _buildCodeText(
            line.text.isEmpty ? ' ' : line.text,
            style: codeStyle.copyWith(color: textColor),
            softWrap: wordWrap,
            query: searchQuery,
            isActiveMatchRow: isActiveMatchRow,
            semantic: semantic,
            scheme: scheme,
          );

    if (wordWrap) {
      return Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            width: 44,
            padding: const EdgeInsets.fromLTRB(6, 3, 6, 2),
            alignment: Alignment.topRight,
            child: lineNoText,
          ),
          Expanded(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(8, 2, 12, 2),
              child: codeText,
            ),
          ),
        ],
      );
    }

    return Container(
      color: bg,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Container(
            width: 44,
            height: 22,
            padding: const EdgeInsets.symmetric(horizontal: 6),
            alignment: Alignment.centerRight,
            color: gutterBg,
            child: lineNoText,
          ),
          Expanded(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(8, 0, 12, 0),
              child: codeText,
            ),
          ),
        ],
      ),
    );
  }
}

class _RenderItem {
  const _RenderItem._({this.hunkHeader, this.unifiedLine, this.splitRow});

  factory _RenderItem.header(String header) =>
      _RenderItem._(hunkHeader: header);

  factory _RenderItem.unified(DiffLine line) =>
      _RenderItem._(unifiedLine: line);

  factory _RenderItem.split(SplitDiffRow row) => _RenderItem._(splitRow: row);

  final String? hunkHeader;
  final DiffLine? unifiedLine;
  final SplitDiffRow? splitRow;
}

class _NoticeCard extends StatelessWidget {
  const _NoticeCard({
    required this.icon,
    required this.title,
    required this.lines,
  });

  final IconData icon;
  final String title;
  final List<String> lines;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final semantic = AppSemanticColors.of(context);
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(12),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 440),
          child: Container(
            padding: const EdgeInsets.all(20),
            decoration: BoxDecoration(
              color: semantic.subtleBg,
              borderRadius: BorderRadius.circular(AppRadius.lg),
              border: Border.all(color: semantic.hairline),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(icon, size: 30, color: scheme.onSurfaceVariant),
                const SizedBox(height: 10),
                Text(
                  title,
                  style: theme.textTheme.titleSmall,
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: 6),
                for (final line in lines)
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: Text(
                      line,
                      style: theme.textTheme.bodySmall,
                      textAlign: TextAlign.center,
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _SplitRowBackdrop extends StatelessWidget {
  const _SplitRowBackdrop({required this.bg, required this.gutterBg});

  final Color? bg;
  final Color? gutterBg;

  @override
  Widget build(BuildContext context) {
    final gutter = gutterBg == null
        ? const SizedBox.expand()
        : Row(
            children: [
              SizedBox(
                width: 44,
                height: double.infinity,
                child: ColoredBox(color: gutterBg!),
              ),
              const Expanded(child: SizedBox.expand()),
            ],
          );
    return bg == null ? gutter : ColoredBox(color: bg!, child: gutter);
  }
}

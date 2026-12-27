import 'package:flutter/material.dart';

import '../../../common/app_locale.dart';
import '../../../common/app_theme.dart';
import '../diff_models.dart';

class DiffFileListPane extends StatefulWidget {
  const DiffFileListPane({
    super.key,
    required this.summary,
    required this.selectedKey,
    required this.searchQuery,
    required this.statusFilter,
    required this.onSearchChanged,
    required this.onStatusFilterChanged,
    required this.onSelect,
    this.searchController,
    this.searchFocusNode,
  });

  final DiffSummary summary;
  final String? selectedKey;
  final String searchQuery;
  final FileChangeStatus? statusFilter;
  final ValueChanged<String> onSearchChanged;
  final ValueChanged<FileChangeStatus?> onStatusFilterChanged;
  final ValueChanged<FileDiffItem> onSelect;
  final TextEditingController? searchController;
  final FocusNode? searchFocusNode;

  static List<FileDiffItem> visibleFileOrder(
    DiffSummary summary, {
    required String searchQuery,
    required FileChangeStatus? statusFilter,
  }) {
    final grouped = _groupFilteredItems(
      summary,
      searchQuery: searchQuery,
      statusFilter: statusFilter,
    );
    final sections = grouped.keys.toList()
      ..sort((a, b) => a.sortOrder.compareTo(b.sortOrder));
    return [
      for (final section in sections) ...grouped[section]!,
    ];
  }

  static Map<DiffSection, List<FileDiffItem>> _groupFilteredItems(
    DiffSummary summary, {
    required String searchQuery,
    required FileChangeStatus? statusFilter,
  }) {
    final q = searchQuery.trim().toLowerCase();
    final grouped = <DiffSection, List<FileDiffItem>>{};
    for (final item in summary.items) {
      if (statusFilter != null && item.status != statusFilter) {
        continue;
      }
      if (q.isNotEmpty &&
          !item.displayPath.toLowerCase().contains(q) &&
          !item.section.label.toLowerCase().contains(q)) {
        continue;
      }
      grouped.putIfAbsent(item.section, () => []).add(item);
    }
    return grouped;
  }

  @override
  State<DiffFileListPane> createState() => _DiffFileListPaneState();
}

sealed class _DiffListEntry {
  const _DiffListEntry();
}

class _DiffSectionHeaderEntry extends _DiffListEntry {
  const _DiffSectionHeaderEntry({
    required this.section,
    required this.count,
    required this.expanded,
  });

  final DiffSection section;
  final int count;
  final bool expanded;
}

class _DiffFileRowEntry extends _DiffListEntry {
  const _DiffFileRowEntry(this.item);

  final FileDiffItem item;
}

class _DiffFileListPaneState extends State<DiffFileListPane> {
  final Set<DiffSection> _collapsed = {};
  final ScrollController _listController = ScrollController();
  List<_DiffListEntry> _entries = const [];

  @override
  void initState() {
    super.initState();
    _rebuildEntries();
  }

  @override
  void dispose() {
    _listController.dispose();
    super.dispose();
  }

  @override
  void didUpdateWidget(covariant DiffFileListPane oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.summary != widget.summary ||
        oldWidget.searchQuery != widget.searchQuery ||
        oldWidget.statusFilter != widget.statusFilter) {
      _rebuildEntries();
    }
    if (oldWidget.selectedKey != widget.selectedKey &&
        widget.selectedKey != null) {
      _scrollToSelected(widget.selectedKey!);
    }
  }

  void _scrollToSelected(String key) {
    final idx = _entries.indexWhere(
      (e) => e is _DiffFileRowEntry && e.item.key == key,
    );
    if (idx < 0 || !_listController.hasClients) return;
    const approxRowHeight = 44.0;
    final target = idx * approxRowHeight;
    final offset = _listController.offset;
    final viewport = _listController.position.viewportDimension;
    if (target < offset) {
      _listController.jumpTo(target);
    } else if (target + approxRowHeight > offset + viewport) {
      _listController.jumpTo(
        (target + approxRowHeight - viewport).clamp(
          0.0,
          _listController.position.maxScrollExtent,
        ),
      );
    }
  }

  void _rebuildEntries() {
    final grouped = DiffFileListPane._groupFilteredItems(
      widget.summary,
      searchQuery: widget.searchQuery,
      statusFilter: widget.statusFilter,
    );
    final sections = grouped.keys.toList()
      ..sort((a, b) => a.sortOrder.compareTo(b.sortOrder));
    final flat = <_DiffListEntry>[];
    for (final section in sections) {
      final items = grouped[section]!;
      final expanded = !_collapsed.contains(section);
      flat.add(
        _DiffSectionHeaderEntry(
          section: section,
          count: items.length,
          expanded: expanded,
        ),
      );
      if (expanded) {
        for (final item in items) {
          flat.add(_DiffFileRowEntry(item));
        }
      }
    }
    _entries = flat;
  }

  void _toggleSection(DiffSection section) {
    setState(() {
      if (!_collapsed.add(section)) {
        _collapsed.remove(section);
      }
      _rebuildEntries();
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final semantic = AppSemanticColors.of(context);
    final summary = widget.summary;
    final searchController = widget.searchController;
    final searchQuery = widget.searchQuery;
    final statusFilter = widget.statusFilter;
    final onSearchChanged = widget.onSearchChanged;
    final onStatusFilterChanged = widget.onStatusFilterChanged;
    final selectedKey = widget.selectedKey;
    final onSelect = widget.onSelect;

    return Container(
      color: semantic.cardBg,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 10, 12, 8),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        tr(
                          '共 ${summary.totalChanges} 个文件变更',
                          '${summary.totalChanges} changed files',
                        ),
                        style: AppTypography.tabularFigures(
                          theme.textTheme.titleSmall!,
                        ),
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    if (summary.addedCount > 0)
                      _CountPill(
                        code: 'A',
                        count: summary.addedCount,
                        bgColor: semantic.successContainer,
                        fgColor: semantic.onSuccessContainer,
                      ),
                    if (summary.modifiedCount > 0) ...[
                      const SizedBox(width: 4),
                      _CountPill(
                        code: 'M',
                        count: summary.modifiedCount,
                        bgColor: semantic.warningContainer,
                        fgColor: semantic.onWarningContainer,
                      ),
                    ],
                    if (summary.deletedCount > 0) ...[
                      const SizedBox(width: 4),
                      _CountPill(
                        code: 'D',
                        count: summary.deletedCount,
                        bgColor: scheme.errorContainer,
                        fgColor: scheme.onErrorContainer,
                      ),
                    ],
                  ],
                ),
                const SizedBox(height: 8),
                TextField(
                  controller: searchController,
                  focusNode: widget.searchFocusNode,
                  onChanged: onSearchChanged,
                  decoration: InputDecoration(
                    hintText: tr('按路径筛选文件…', 'Filter files by path…'),
                    prefixIcon: const Icon(Icons.search, size: 16),
                    prefixIconConstraints: const BoxConstraints(
                      minWidth: 34,
                      minHeight: 32,
                    ),
                    suffixIcon: searchQuery.isNotEmpty
                        ? IconButton(
                            tooltip: tr('清空筛选', 'Clear filter'),
                            icon: const Icon(Icons.close, size: 15),
                            onPressed: () {
                              searchController?.clear();
                              onSearchChanged('');
                            },
                          )
                        : null,
                    suffixIconConstraints: const BoxConstraints(
                      minWidth: 32,
                      minHeight: 32,
                    ),
                    contentPadding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 8,
                    ),
                  ),
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: scheme.onSurface,
                  ),
                ),
                const SizedBox(height: 8),
                SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    children: [
                      _FilterChipButton(
                        label: tr('全部', 'All'),
                        selected: statusFilter == null,
                        onTap: () => onStatusFilterChanged(null),
                      ),
                      const SizedBox(width: 6),
                      for (final status in FileChangeStatus.values) ...[
                        _FilterChipButton(
                          label: status.label,
                          selected: statusFilter == status,
                          onTap: () => onStatusFilterChanged(
                            statusFilter == status ? null : status,
                          ),
                        ),
                        const SizedBox(width: 6),
                      ],
                    ],
                  ),
                ),
              ],
            ),
          ),
          const Divider(),
          Expanded(
            child: _entries.isEmpty
                ? Center(
                    child: Padding(
                      padding: const EdgeInsets.all(16),
                      child: Text(
                        tr('没有匹配的文件变更', 'No matching file changes'),
                        style: theme.textTheme.bodySmall,
                      ),
                    ),
                  )
                : ListView.builder(
                    controller: _listController,
                    padding: const EdgeInsets.symmetric(vertical: 6),
                    itemCount: _entries.length,
                    itemBuilder: (context, index) {
                      final entry = _entries[index];
                      return switch (entry) {
                        _DiffSectionHeaderEntry() => InkWell(
                          onTap: () => _toggleSection(entry.section),
                          child: Padding(
                            padding: const EdgeInsets.fromLTRB(10, 6, 10, 6),
                            child: Row(
                              children: [
                                Icon(
                                  entry.expanded
                                      ? Icons.keyboard_arrow_down
                                      : Icons.keyboard_arrow_right,
                                  size: 16,
                                  color: scheme.onSurfaceVariant,
                                ),
                                const SizedBox(width: 4),
                                Expanded(
                                  child: Text(
                                    entry.section.label,
                                    style: theme.textTheme.labelMedium
                                        ?.copyWith(
                                          color: scheme.onSurfaceVariant,
                                          fontWeight: FontWeight.w600,
                                        ),
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                ),
                                Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 6,
                                    vertical: 1,
                                  ),
                                  decoration: BoxDecoration(
                                    color: semantic.subtleBg,
                                    borderRadius: BorderRadius.circular(
                                      AppRadius.lg,
                                    ),
                                  ),
                                  child: Text(
                                    '${entry.count}',
                                    style: AppTypography.tabularFigures(
                                      theme.textTheme.labelSmall!,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                        _DiffFileRowEntry() => _FileRow(
                          item: entry.item,
                          selected: entry.item.key == selectedKey,
                          onTap: () => onSelect(entry.item),
                        ),
                      };
                    },
                  ),
          ),
        ],
      ),
    );
  }
}

class _FileRow extends StatelessWidget {
  const _FileRow({
    required this.item,
    required this.selected,
    required this.onTap,
  });

  final FileDiffItem item;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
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

    return InkWell(
      onTap: onTap,
      child: Container(
        padding: EdgeInsets.fromLTRB(selected ? 11 : 14, 7, 10, 7),
        decoration: BoxDecoration(
          color: selected
              ? scheme.primaryContainer.withValues(alpha: 0.7)
              : null,
          border: selected
              ? Border(
                  left: BorderSide(width: 3, color: scheme.primary),
                )
              : null,
        ),
        child: Row(
          children: [
            Container(
              width: 18,
              height: 18,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: badgeBg,
                borderRadius: BorderRadius.circular(AppRadius.xs),
              ),
              child: Text(
                item.status.code,
                style: theme.textTheme.labelSmall?.copyWith(
                  color: badgeFg,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    item.displayPath,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: selected
                          ? scheme.onPrimaryContainer
                          : scheme.onSurface,
                      fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
                    ),
                  ),
                  Text(
                    _sizeSummary(item),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: AppTypography.tabularFigures(
                      theme.textTheme.labelSmall!,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  String _sizeSummary(FileDiffItem item) {
    final b = item.before?.sizeBytes;
    final a = item.after?.sizeBytes;
    if (b == null && a != null) return _fmtBytes(a);
    if (b != null && a == null) return _fmtBytes(b);
    if (b != null && a != null) return '${_fmtBytes(b)} → ${_fmtBytes(a)}';
    return '';
  }

  String _fmtBytes(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }
}

class _CountPill extends StatelessWidget {
  const _CountPill({
    required this.code,
    required this.count,
    required this.bgColor,
    required this.fgColor,
  });

  final String code;
  final int count;
  final Color bgColor;
  final Color fgColor;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: bgColor,
        borderRadius: BorderRadius.circular(AppRadius.xs),
      ),
      child: Text(
        '$code $count',
        style: AppTypography.tabularFigures(
          Theme.of(context).textTheme.labelSmall!,
        ).copyWith(
          color: fgColor,
          fontWeight: FontWeight.w700,
        ),
      ),
    );
  }
}

class _FilterChipButton extends StatelessWidget {
  const _FilterChipButton({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final semantic = AppSemanticColors.of(context);
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(AppRadius.sm),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
        decoration: BoxDecoration(
          color: selected ? scheme.primaryContainer : semantic.subtleBg,
          borderRadius: BorderRadius.circular(AppRadius.sm),
          border: Border.all(
            color: selected
                ? scheme.primary.withValues(alpha: 0.5)
                : semantic.hairline,
          ),
        ),
        child: Text(
          label,
          style: Theme.of(context).textTheme.labelSmall?.copyWith(
            color: selected
                ? scheme.onPrimaryContainer
                : scheme.onSurfaceVariant,
            fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
          ),
        ),
      ),
    );
  }
}

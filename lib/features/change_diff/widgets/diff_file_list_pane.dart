import 'package:flutter/material.dart';

import '../../../common/app_locale.dart';
import '../../../common/app_theme.dart';
import '../diff_models.dart';

class DiffFileListPane extends StatelessWidget {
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
  });

  final DiffSummary summary;
  final String? selectedKey;
  final String searchQuery;
  final FileChangeStatus? statusFilter;
  final ValueChanged<String> onSearchChanged;
  final ValueChanged<FileChangeStatus?> onStatusFilterChanged;
  final ValueChanged<FileDiffItem> onSelect;
  final TextEditingController? searchController;

  List<FileDiffItem> get _filteredItems {
    final q = searchQuery.trim().toLowerCase();
    return summary.items.where((item) {
      if (statusFilter != null && item.status != statusFilter) return false;
      if (q.isEmpty) return true;
      return item.displayPath.toLowerCase().contains(q) ||
          item.section.label.toLowerCase().contains(q);
    }).toList();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final filtered = _filteredItems;
    final grouped = <DiffSection, List<FileDiffItem>>{};
    for (final item in filtered) {
      grouped.putIfAbsent(item.section, () => []).add(item);
    }
    final sections = grouped.keys.toList()
      ..sort((a, b) => a.sortOrder.compareTo(b.sortOrder));

    return Container(
      color: AppTheme.cardBg(context),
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
                        style: theme.textTheme.titleSmall,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    if (summary.addedCount > 0)
                      _CountPill(
                        code: 'A',
                        count: summary.addedCount,
                        color: AppTheme.success(context),
                      ),
                    if (summary.modifiedCount > 0) ...[
                      const SizedBox(width: 4),
                      _CountPill(
                        code: 'M',
                        count: summary.modifiedCount,
                        color: AppTheme.warning(context),
                      ),
                    ],
                    if (summary.deletedCount > 0) ...[
                      const SizedBox(width: 4),
                      _CountPill(
                        code: 'D',
                        count: summary.deletedCount,
                        color: scheme.error,
                      ),
                    ],
                  ],
                ),
                const SizedBox(height: 8),
                TextField(
                  controller: searchController,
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
            child: filtered.isEmpty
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
                    padding: const EdgeInsets.symmetric(vertical: 6),
                    itemCount: sections.length,
                    itemBuilder: (context, index) {
                      final section = sections[index];
                      final items = grouped[section]!;
                      return _SectionGroup(
                        section: section,
                        items: items,
                        selectedKey: selectedKey,
                        onSelect: onSelect,
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }
}

class _SectionGroup extends StatefulWidget {
  const _SectionGroup({
    required this.section,
    required this.items,
    required this.selectedKey,
    required this.onSelect,
  });

  final DiffSection section;
  final List<FileDiffItem> items;
  final String? selectedKey;
  final ValueChanged<FileDiffItem> onSelect;

  @override
  State<_SectionGroup> createState() => _SectionGroupState();
}

class _SectionGroupState extends State<_SectionGroup> {
  bool _expanded = true;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        InkWell(
          onTap: () => setState(() => _expanded = !_expanded),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(10, 6, 10, 6),
            child: Row(
              children: [
                Icon(
                  _expanded
                      ? Icons.keyboard_arrow_down
                      : Icons.keyboard_arrow_right,
                  size: 16,
                  color: scheme.onSurfaceVariant,
                ),
                const SizedBox(width: 4),
                Expanded(
                  child: Text(
                    widget.section.label,
                    style: theme.textTheme.labelMedium?.copyWith(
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
                    color: AppTheme.subtleBg(context),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Text(
                    '${widget.items.length}',
                    style: theme.textTheme.labelSmall,
                  ),
                ),
              ],
            ),
          ),
        ),
        if (_expanded)
          for (final item in widget.items)
            _FileRow(
              item: item,
              selected: item.key == widget.selectedKey,
              onTap: () => widget.onSelect(item),
            ),
      ],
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
    final statusColor = switch (item.status) {
      FileChangeStatus.added => AppTheme.success(context),
      FileChangeStatus.modified => AppTheme.warning(context),
      FileChangeStatus.deleted => scheme.error,
    };

    return InkWell(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.fromLTRB(14, 7, 10, 7),
        decoration: BoxDecoration(
          color: selected
              ? scheme.primaryContainer.withValues(alpha: 0.7)
              : null,
          border: Border(
            left: BorderSide(
              width: 3,
              color: selected ? scheme.primary : Colors.transparent,
            ),
          ),
        ),
        child: Row(
          children: [
            Container(
              width: 18,
              height: 18,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: statusColor.withValues(alpha: 0.14),
                borderRadius: BorderRadius.circular(4),
              ),
              child: Text(
                item.status.code,
                style: theme.textTheme.labelSmall?.copyWith(
                  color: statusColor,
                  fontWeight: FontWeight.w700,
                  fontSize: 10.5,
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
                    style: theme.textTheme.labelSmall?.copyWith(fontSize: 10.5),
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
    required this.color,
  });

  final String code;
  final int count;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(5),
      ),
      child: Text(
        '$code $count',
        style: Theme.of(context).textTheme.labelSmall?.copyWith(
          color: color,
          fontWeight: FontWeight.w700,
          fontSize: 10.5,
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
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(6),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
        decoration: BoxDecoration(
          color: selected ? scheme.primaryContainer : AppTheme.subtleBg(context),
          borderRadius: BorderRadius.circular(6),
          border: Border.all(
            color: selected
                ? scheme.primary.withValues(alpha: 0.5)
                : AppTheme.hairline(context),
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

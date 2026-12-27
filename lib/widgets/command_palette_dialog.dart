import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../common/app_locale.dart';
import '../common/app_theme.dart';

class CommandPaletteItem {
  const CommandPaletteItem({
    required this.id,
    required this.title,
    required this.onExecute,
    this.subtitle,
    this.category,
    this.shortcutHint,
    this.icon = Icons.terminal_outlined,
    this.keywords = '',
    this.enabled = true,
  });

  final String id;
  final String title;
  final String? subtitle;
  final String? category;
  final String? shortcutHint;
  final IconData icon;
  final String keywords;
  final bool enabled;
  final VoidCallback onExecute;
}

class CommandPaletteDialog extends StatefulWidget {
  const CommandPaletteDialog({super.key, required this.items});

  final List<CommandPaletteItem> items;

  static Future<void> show(
    BuildContext context, {
    required List<CommandPaletteItem> items,
  }) async {
    final selected = await showDialog<CommandPaletteItem>(
      context: context,
      barrierDismissible: true,
      builder: (_) => CommandPaletteDialog(items: items),
    );
    if (selected != null && selected.enabled && context.mounted) {
      selected.onExecute();
    }
  }

  @override
  State<CommandPaletteDialog> createState() => _CommandPaletteDialogState();
}

class _CommandPaletteDialogState extends State<CommandPaletteDialog> {
  final TextEditingController _queryController = TextEditingController();
  final ScrollController _scrollController = ScrollController();
  late final FocusNode _searchFocusNode = FocusNode(
    onKeyEvent: _handleSearchKeyEvent,
  );

  String _query = '';
  int _selectedIndex = 0;

  @override
  void dispose() {
    _queryController.dispose();
    _scrollController.dispose();
    _searchFocusNode.dispose();
    super.dispose();
  }

  List<CommandPaletteItem> get _filteredItems {
    final q = _query.trim().toLowerCase();
    if (q.isEmpty) return widget.items;
    final terms = q.split(RegExp(r'\s+')).where((t) => t.isNotEmpty).toList();
    return widget.items
        .where((item) {
          final haystack = [
            item.title,
            item.subtitle ?? '',
            item.category ?? '',
            item.keywords,
            item.id,
          ].join(' ').toLowerCase();
          return terms.every(haystack.contains);
        })
        .toList(growable: false);
  }

  KeyEventResult _handleSearchKeyEvent(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    final filtered = _filteredItems;
    if (event.logicalKey == LogicalKeyboardKey.escape) {
      if (event is KeyDownEvent) {
        Navigator.of(context).pop();
      }
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.arrowDown) {
      if (filtered.isNotEmpty) {
        setState(() {
          _selectedIndex = (_selectedIndex + 1).clamp(0, filtered.length - 1);
        });
        _ensureSelectionVisible();
      }
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.arrowUp) {
      if (filtered.isNotEmpty) {
        setState(() {
          _selectedIndex = (_selectedIndex - 1).clamp(0, filtered.length - 1);
        });
        _ensureSelectionVisible();
      }
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.enter ||
        event.logicalKey == LogicalKeyboardKey.numpadEnter) {
      if (event is KeyDownEvent && filtered.isNotEmpty) {
        final item = filtered[_selectedIndex.clamp(0, filtered.length - 1)];
        if (item.enabled) {
          Navigator.of(context).pop(item);
        }
      }
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  void _ensureSelectionVisible() {
    if (!_scrollController.hasClients) return;
    const itemHeight = 56.0;
    final targetOffset = _selectedIndex * itemHeight;
    final currentOffset = _scrollController.offset;
    final viewport = _scrollController.position.viewportDimension;
    if (targetOffset < currentOffset) {
      _scrollController.jumpTo(targetOffset);
    } else if (targetOffset + itemHeight > currentOffset + viewport) {
      _scrollController.jumpTo(
        (targetOffset + itemHeight - viewport).clamp(
          0.0,
          _scrollController.position.maxScrollExtent,
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final semantic = AppSemanticColors.of(context);
    final filtered = _filteredItems;
    final activeIndex = filtered.isEmpty
        ? -1
        : _selectedIndex.clamp(0, filtered.length - 1);

    return Dialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 24, vertical: 40),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppRadius.xl),
        side: BorderSide(color: semantic.hairline),
      ),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 620, maxHeight: 480),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 14, 14, 10),
              child: TextField(
                controller: _queryController,
                focusNode: _searchFocusNode,
                autofocus: true,
                onChanged: (value) {
                  setState(() {
                    _query = value;
                    _selectedIndex = 0;
                  });
                },
                decoration: InputDecoration(
                  prefixIcon: const Icon(Icons.search, size: 18),
                  hintText: tr(
                    '输入命令、页面或 MCP 名称…',
                    'Type a command, tab, or MCP server…',
                  ),
                  suffixIcon: _query.isNotEmpty
                      ? IconButton(
                          tooltip: tr('清空', 'Clear'),
                          icon: const Icon(Icons.close, size: 16),
                          onPressed: () {
                            _queryController.clear();
                            setState(() {
                              _query = '';
                              _selectedIndex = 0;
                            });
                            _searchFocusNode.requestFocus();
                          },
                        )
                      : Container(
                          margin: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 6,
                          ),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 2,
                          ),
                          decoration: BoxDecoration(
                            color: semantic.subtleBg,
                            borderRadius: BorderRadius.circular(AppRadius.xs),
                            border: Border.all(color: semantic.hairline),
                          ),
                          child: Text(
                            'Esc',
                            style: AppTypography.monoOf(
                              context,
                              fontSize: 11,
                              color: scheme.onSurfaceVariant,
                            ),
                          ),
                        ),
                ),
                style: theme.textTheme.bodyMedium,
              ),
            ),
            const Divider(),
            Flexible(
              child: filtered.isEmpty
                  ? Padding(
                      padding: const EdgeInsets.all(24),
                      child: Center(
                        child: Text(
                          tr('没有匹配的命令', 'No matching commands'),
                          style: theme.textTheme.bodySmall,
                        ),
                      ),
                    )
                  : ListView.builder(
                      controller: _scrollController,
                      shrinkWrap: true,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 6,
                      ),
                      itemExtent: 56,
                      itemCount: filtered.length,
                      itemBuilder: (context, index) {
                        final item = filtered[index];
                        final selected = index == activeIndex;
                        return _CommandRow(
                          item: item,
                          selected: selected,
                          onTap: item.enabled
                              ? () => Navigator.of(context).pop(item)
                              : null,
                        );
                      },
                    ),
            ),
            const Divider(),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
              child: Row(
                children: [
                  Text(
                    tr(
                      '↑↓ 选择  ·  Enter 执行  ·  Esc 关闭',
                      '↑↓ Select  ·  Enter Run  ·  Esc Close',
                    ),
                    style: theme.textTheme.labelSmall,
                  ),
                  const Spacer(),
                  Text(
                    tr(
                      '${filtered.length} 项',
                      '${filtered.length} items',
                    ),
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
}

class _CommandRow extends StatelessWidget {
  const _CommandRow({
    required this.item,
    required this.selected,
    required this.onTap,
  });

  final CommandPaletteItem item;
  final bool selected;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final semantic = AppSemanticColors.of(context);

    final fg = !item.enabled
        ? scheme.onSurfaceVariant.withValues(alpha: 0.45)
        : selected
        ? scheme.onPrimaryContainer
        : scheme.onSurface;

    return Material(
      color: selected ? scheme.primaryContainer : Colors.transparent,
      borderRadius: BorderRadius.circular(AppRadius.md),
      child: InkWell(
        borderRadius: BorderRadius.circular(AppRadius.md),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          child: Row(
            children: [
              Icon(
                item.icon,
                size: 18,
                color: selected && item.enabled ? scheme.primary : fg,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      item.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.labelLarge?.copyWith(
                        color: fg,
                        fontWeight: selected
                            ? FontWeight.w600
                            : FontWeight.w500,
                      ),
                    ),
                    if (item.subtitle != null && item.subtitle!.isNotEmpty)
                      Text(
                        item.subtitle!,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: !item.enabled
                              ? scheme.onSurfaceVariant.withValues(alpha: 0.45)
                              : scheme.onSurfaceVariant,
                        ),
                      ),
                  ],
                ),
              ),
              if (item.category != null) ...[
                const SizedBox(width: 8),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 6,
                    vertical: 2,
                  ),
                  decoration: BoxDecoration(
                    color: semantic.subtleBg,
                    borderRadius: BorderRadius.circular(AppRadius.xs),
                    border: Border.all(color: semantic.hairline),
                  ),
                  child: Text(
                    item.category!,
                    style: theme.textTheme.labelSmall,
                  ),
                ),
              ],
              if (item.shortcutHint != null) ...[
                const SizedBox(width: 6),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 6,
                    vertical: 2,
                  ),
                  decoration: BoxDecoration(
                    color: semantic.subtleBg,
                    borderRadius: BorderRadius.circular(AppRadius.xs),
                    border: Border.all(color: semantic.hairline),
                  ),
                  child: Text(
                    item.shortcutHint!,
                    style: AppTypography.monoOf(
                      context,
                      fontSize: 11,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

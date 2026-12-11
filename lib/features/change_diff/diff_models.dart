import 'dart:typed_data';

import '../../common/app_locale.dart';

enum DiffCompareMode {
  uncommitted,
  pendingApply,
  backupHistory;

  String get label => switch (this) {
    DiffCompareMode.uncommitted => tr('未上传改动', 'Uncommitted'),
    DiffCompareMode.pendingApply => tr('待应用预览', 'Pending Apply'),
    DiffCompareMode.backupHistory => tr('历史备份', 'Backups'),
  };

  String get description => switch (this) {
    DiffCompareMode.uncommitted => tr(
      '对比当前本地正式配置与上次同步建立的基线快照，查看即将上传的内容变化。',
      'Compare live local configuration against the last sync baseline to inspect pending uploads.',
    ),
    DiffCompareMode.pendingApply => tr(
      '对比本地 Hub 缓存目录与当前正式目录，预览点击「应用文件夹资源」将会写入、覆盖或删除的文件。',
      'Compare local Hub cache against live directories to preview what Apply Folder resources will change.',
    ),
    DiffCompareMode.backupHistory => tr(
      '将自动备份或手动导出的压缩包与当前本地配置对比（或对比任意两份备份），支持按单个文件还原。',
      'Compare any auto/manual backup zip against live local config (or two backups) with single-file restore.',
    ),
  };
}

enum DiffSection {
  catalog,
  skill,
  command,
  rule,
  hook,
  antigravityPlugins,
  codexAgents;

  int get sortOrder => index;

  String get label => switch (this) {
    DiffSection.catalog => tr('MCP 清单', 'MCP Catalog'),
    DiffSection.skill => 'Skill',
    DiffSection.command => 'Command',
    DiffSection.rule => 'Rule',
    DiffSection.hook => 'Hook',
    DiffSection.antigravityPlugins => tr(
      'Antigravity 插件与配置',
      'Antigravity Plugins & Config',
    ),
    DiffSection.codexAgents => 'Codex AGENTS.md',
  };
}

enum FileChangeStatus {
  added,
  modified,
  deleted;

  String get code => switch (this) {
    FileChangeStatus.added => 'A',
    FileChangeStatus.modified => 'M',
    FileChangeStatus.deleted => 'D',
  };

  String get label => switch (this) {
    FileChangeStatus.added => tr('新增', 'Added'),
    FileChangeStatus.modified => tr('修改', 'Modified'),
    FileChangeStatus.deleted => tr('删除', 'Deleted'),
  };
}

class SnapshotFileEntry {
  const SnapshotFileEntry({
    required this.key,
    required this.section,
    required this.displayPath,
    required this.sizeBytes,
    required this.sha256Hex,
    required this.loadBytes,
    this.localAbsolutePath,
  });

  final String key;
  final DiffSection section;
  final String displayPath;
  final int sizeBytes;
  final String sha256Hex;
  final Future<Uint8List?> Function() loadBytes;
  final String? localAbsolutePath;
}

class FileDiffItem {
  const FileDiffItem({
    required this.key,
    required this.section,
    required this.displayPath,
    required this.status,
    this.before,
    this.after,
    this.isBinary = false,
    this.isTooLarge = false,
    this.canRestoreFromBefore = false,
  });

  final String key;
  final DiffSection section;
  final String displayPath;
  final FileChangeStatus status;
  final SnapshotFileEntry? before;
  final SnapshotFileEntry? after;
  final bool isBinary;
  final bool isTooLarge;
  final bool canRestoreFromBefore;

  bool get isTextDiffable => !isBinary && !isTooLarge;

  String? get localAbsolutePath =>
      after?.localAbsolutePath ?? before?.localAbsolutePath;
}

class DiffSummary {
  const DiffSummary({
    required this.mode,
    required this.beforeLabel,
    required this.afterLabel,
    required this.computedAt,
    required this.hasBaseline,
    this.baselineNote,
    this.items = const [],
  });

  final DiffCompareMode mode;
  final String beforeLabel;
  final String afterLabel;
  final DateTime computedAt;
  final bool hasBaseline;
  final String? baselineNote;
  final List<FileDiffItem> items;

  int get addedCount =>
      items.where((e) => e.status == FileChangeStatus.added).length;
  int get modifiedCount =>
      items.where((e) => e.status == FileChangeStatus.modified).length;
  int get deletedCount =>
      items.where((e) => e.status == FileChangeStatus.deleted).length;
  int get totalChanges => items.length;
  bool get hasChanges => items.isNotEmpty;

  Map<DiffSection, List<FileDiffItem>> get groupedBySection {
    final grouped = <DiffSection, List<FileDiffItem>>{};
    for (final item in items) {
      grouped.putIfAbsent(item.section, () => []).add(item);
    }
    final sortedKeys = grouped.keys.toList()
      ..sort((a, b) => a.sortOrder.compareTo(b.sortOrder));
    return {for (final key in sortedKeys) key: grouped[key]!};
  }
}

class BackupArchiveOption {
  const BackupArchiveOption({
    required this.path,
    required this.fileName,
    required this.modifiedAt,
    required this.sizeBytes,
    required this.isAuto,
  });

  final String path;
  final String fileName;
  final DateTime modifiedAt;
  final int sizeBytes;
  final bool isAuto;
}

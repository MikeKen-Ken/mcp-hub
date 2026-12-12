import 'dart:io';

import '../../../common/resilient_file_ops.dart';
import 'cursor_rule_markdown.dart';

/// One Cursor rule converted into an AGENTS.md section.
class CodexAgentsRuleItem {
  const CodexAgentsRuleItem({
    required this.relativePath,
    required this.heading,
    required this.alwaysApply,
  });

  final String relativePath;
  final String heading;
  final bool alwaysApply;
}

/// Batch-convert Cursor `~/.cursor/rules/**/*.{mdc,md}` into Codex `AGENTS.md`.
class CursorToCodexAgentsConverter {
  const CursorToCodexAgentsConverter();

  static const managedHeader = '# Global working rules';

  static const managedPreamble =
      'These rules were converted from `~/.gemini/GEMINI.md` (or global rules) '
      'and apply to every Codex project. A project-level `AGENTS.md` or '
      '`AGENTS.override.md` may add to or override them.';

  static const emptyRulesNote =
      '(The global rules source is empty; no sections were written.)';

  /// Read global rule file (e.g. `GEMINI.md`) or `.mdc`/`.md` directory under
  /// [cursorRulesDir] and write [agentsMdPath].
  Future<List<CodexAgentsRuleItem>> convertAll({
    required String cursorRulesDir,
    required String agentsMdPath,
  }) async {
    if (FileSystemEntity.typeSync(cursorRulesDir) ==
        FileSystemEntityType.notFound) {
      throw StateError('Rule source does not exist: $cursorRulesDir');
    }

    final rules = await CursorRuleMarkdown.loadGlobalRules(cursorRulesDir);
    final items = [
      for (final r in rules)
        CodexAgentsRuleItem(
          relativePath: r.relativePath,
          heading: r.heading,
          alwaysApply: r.alwaysApply ?? false,
        ),
    ];
    final sections = [
      for (final r in rules) '## ${r.heading}\n\n${r.body}',
    ];

    final out = File(agentsMdPath);
    final existing = await out.exists() ? await out.readAsString() : '';
    final hasMarkers =
        existing.contains(CursorRuleMarkdown.rulesBegin) ||
        existing.contains(CursorRuleMarkdown.rulesEnd);

    await out.parent.create(recursive: true);
    final managed = StringBuffer()
      ..writeln(CursorRuleMarkdown.rulesBegin)
      ..writeln(managedHeader)
      ..writeln()
      ..writeln(managedPreamble)
      ..writeln();
    if (sections.isEmpty) {
      managed.writeln(emptyRulesNote);
    } else {
      managed.writeln(sections.join('\n\n'));
    }
    managed.writeln(CursorRuleMarkdown.rulesEnd);
    final managedBlock = managed.toString().trimRight();

    if (hasMarkers) {
      await ResilientFileOps.writeStringIfChanged(
        out,
        CursorRuleMarkdown.mergeMarked(
          existing,
          managedBlock,
          targetName: 'AGENTS.md',
        ),
      );
      return items;
    }

    final normalizedExisting = existing.replaceAll('\r\n', '\n').trimLeft();
    final isLegacyMarkerlessHubFile =
        normalizedExisting.startsWith(managedHeader) &&
        normalizedExisting.contains(managedPreamble);
    if (normalizedExisting.trim().isEmpty || isLegacyMarkerlessHubFile) {
      await ResilientFileOps.writeStringIfChanged(out, '$managedBlock\n');
      return items;
    }

    await ResilientFileOps.writeStringIfChanged(
      out,
      CursorRuleMarkdown.mergeMarked(
        existing,
        managedBlock,
        targetName: 'AGENTS.md',
      ),
    );
    return items;
  }
}

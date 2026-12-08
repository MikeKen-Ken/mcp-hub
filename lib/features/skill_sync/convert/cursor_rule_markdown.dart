import 'dart:io';

import 'package:path/path.dart' as p;

import 'skill_md_document.dart';

/// 解析后用于生成全局 `AGENTS.md` / `GEMINI.md` / `.mdc` 的单条规则。
class ParsedCursorRule {
  const ParsedCursorRule({
    required this.relativePath,
    required this.heading,
    required this.body,
    required this.alwaysApply,
  });

  final String relativePath;
  final String heading;
  final String body;
  final bool? alwaysApply;
}

/// 统一加载单文件 `GEMINI.md` 或 `.mdc` / `.md` 规则目录，供各目标平台全局规则转换器复用。
abstract final class CursorRuleMarkdown {
  static const rulesBegin = '<!-- mcp-hub:cursor-rules:begin -->';
  static const rulesEnd = '<!-- mcp-hub:cursor-rules:end -->';

  /// 读取可全局注入的规则（支持单文件如 `~/.gemini/GEMINI.md` 或规则目录）：
  /// - 若 [sourcePath] 是文件：读取全文，剥离可能残留的 `mcp-hub:cursor-rules` 包装后返回单条规则；
  /// - 若 [sourcePath] 是目录：递归读取 `.mdc` 与 `.md`，跳过 `alwaysApply: false`，按优先级排序。
  static Future<List<ParsedCursorRule>> loadGlobalRules(String sourcePath) async {
    final type = FileSystemEntity.typeSync(sourcePath, followLinks: false);
    if (type == FileSystemEntityType.notFound) return const [];
    if (type == FileSystemEntityType.file) {
      return _loadSingleRuleFile(sourcePath);
    }

    final source = Directory(sourcePath);
    if (!await source.exists()) return const [];

    final files = <File>[];
    await for (final entity in source.list(
      recursive: true,
      followLinks: false,
    )) {
      if (entity is! File || !isRuleFile(entity.path)) continue;
      final relative = p.relative(entity.path, from: source.path);
      if (p.split(relative).any((part) => part.startsWith('.'))) continue;
      files.add(entity);
    }
    files.sort((a, b) => a.path.toLowerCase().compareTo(b.path.toLowerCase()));

    final always = <ParsedCursorRule>[];
    final rest = <ParsedCursorRule>[];
    for (final file in files) {
      final relative = p.normalize(p.relative(file.path, from: source.path));
      final doc = await SkillMdDocument.parseFile(file.path);
      if (doc.alwaysApply == false) continue;

      final body = normalizeBody(doc.body);
      if (body.isEmpty) continue;

      final heading = _headingFor(doc: doc, relativePath: relative);
      final rule = ParsedCursorRule(
        relativePath: relative,
        heading: heading,
        body: body,
        alwaysApply: doc.alwaysApply,
      );
      (doc.alwaysApply == true ? always : rest).add(rule);
    }
    return [...always, ...rest];
  }

  static Future<List<ParsedCursorRule>> _loadSingleRuleFile(
    String filePath,
  ) async {
    final file = File(filePath);
    if (!await file.exists()) return const [];
    var raw = await file.readAsString();
    raw = stripLegacyManagedWrapper(raw);
    final doc = SkillMdDocument.parse(raw);
    if (doc.alwaysApply == false) return const [];

    final body = normalizeBody(doc.body);
    if (body.isEmpty) return const [];
    final heading = _headingFor(
      doc: doc,
      relativePath: p.basename(filePath),
    );
    return [
      ParsedCursorRule(
        relativePath: p.basename(filePath),
        heading: heading,
        body: body,
        alwaysApply: doc.alwaysApply ?? true,
      ),
    ];
  }

  /// 剥除旧版 `<!-- mcp-hub:cursor-rules:begin/end -->` 及自动生成的转换提示头。
  static String stripLegacyManagedWrapper(String raw) {
    var text = raw.replaceAll('\r\n', '\n').trim();
    text = text.replaceAll(rulesBegin, '').replaceAll(rulesEnd, '').trim();
    text = text.replaceFirst(
      RegExp(r'^#\s+Rules converted from Cursor\s*\n+Antigravity applies[^\n]*\n+'),
      '',
    );
    return text.trim();
  }

  static bool isRuleFile(String path) {
    final ext = p.extension(path).toLowerCase();
    return ext == '.mdc' || ext == '.md';
  }

  static String normalizeBody(String body) {
    final lines = body.replaceAll('\r\n', '\n').split('\n');
    while (lines.isNotEmpty && lines.first.trim().isEmpty) {
      lines.removeAt(0);
    }
    while (lines.isNotEmpty && lines.last.trim().isEmpty) {
      lines.removeLast();
    }
    if (lines.isNotEmpty && lines.first.trim().startsWith('# ')) {
      lines.removeAt(0);
      while (lines.isNotEmpty && lines.first.trim().isEmpty) {
        lines.removeAt(0);
      }
    }
    return lines.join('\n').trim();
  }

  static String mergeMarked(
    String existing,
    String managed, {
    String beginMarker = rulesBegin,
    String endMarker = rulesEnd,
    required String targetName,
  }) {
    final begin = existing.indexOf(beginMarker);
    final end = existing.indexOf(endMarker);
    if (begin >= 0 && end > begin) {
      final after = end + endMarker.length;
      return existing.replaceRange(begin, after, managed);
    }
    if (begin >= 0 || end >= 0) {
      throw FormatException(
        '$targetName cursor-rules markers are incomplete; nothing was written',
      );
    }
    if (existing.trim().isEmpty) return '$managed\n';
    return '${existing.trimRight()}\n\n$managed\n';
  }

  static String _headingFor({
    required SkillMdDocument doc,
    required String relativePath,
  }) {
    final fromTitle = doc.title;
    if (fromTitle != null && fromTitle.isNotEmpty) return fromTitle;

    final fromDescription = doc.frontmatter['description']?.trim();
    if (fromDescription != null && fromDescription.isNotEmpty) {
      return fromDescription;
    }

    return p.basenameWithoutExtension(relativePath).replaceAll('-', ' ');
  }
}

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mcp_hub/features/skill_sync/orphan_skills_cleaner.dart';
import 'package:mcp_hub/features/skill_sync/skill_target.dart';
import 'package:path/path.dart' as p;

void main() {
  group('OrphanSkillsCleaner', () {
    late Directory temp;
    const cleaner = OrphanSkillsCleaner();

    setUp(() => temp = Directory.systemTemp.createTempSync('orphan_cleaner_'));
    tearDown(() => temp.deleteSync(recursive: true));

    File file(String relative, [String content = 'x']) {
      final f = File(p.join(temp.path, relative));
      f.parent.createSync(recursive: true);
      f.writeAsStringSync(content);
      return f;
    }

    test('scans extra skills across targets and ignores dot dirs', () async {
      final sourceDir = p.join(temp.path, 'agy');
      final cursorDir = p.join(temp.path, 'cursor');
      final codexDir = p.join(temp.path, 'codex');
      final openCodeDir = p.join(temp.path, 'opencode');
      final codexCacheDir = p.join(temp.path, 'cache', 'codex');

      file('agy/alpha/SKILL.md', '---\nname: alpha\ndescription: Alpha\n---\n');
      file('agy/My Skill/SKILL.md', '# My Skill\n');

      // Matching skills should NOT be reported.
      file('cursor/alpha/SKILL.md', 'ok');
      file('cursor/My Skill/SKILL.md', 'ok');
      file('codex/alpha/SKILL.md', 'ok');
      file('opencode/alpha/SKILL.md', 'ok');

      // Dot directories must be ignored.
      file('codex/.system/SKILL.md', 'system');

      // Real extras across multiple targets.
      file(
        'codex/old-skill/SKILL.md',
        '---\nname: old-skill\ndescription: Old leftover skill\n---\n',
      );
      file('opencode/old-skill/SKILL.md', 'old');
      file('opencode/marketplace-skill/SKILL.md', 'keep');

      // Obsolete codex cache.
      file('cache/codex/legacy/SKILL.md', 'legacy');

      final scan = await cleaner.scan(
        cursorSkillsDir: sourceDir,
        targetSkillDirs: {
          SkillTarget.cursor: cursorDir,
          SkillTarget.codex: codexDir,
          SkillTarget.openCode: openCodeDir,
        },
        obsoleteCodexCacheDir: codexCacheDir,
      );

      expect(scan.obsoleteCodexCacheExists, isTrue);
      expect(scan.obsoleteCodexCachePath, codexCacheDir);
      expect(scan.entries.map((e) => e.name).toList(), [
        'marketplace-skill',
        'old-skill',
      ]);

      final old = scan.entries.firstWhere((e) => e.name == 'old-skill');
      expect(old.description, 'Old leftover skill');
      expect(old.locations.map((l) => l.target).toList(), [
        SkillTarget.codex,
        SkillTarget.openCode,
      ]);
    });

    test('deleteSelected deletes only checked skills and obsolete codex cache', () async {
      final sourceDir = p.join(temp.path, 'agy');
      final codexDir = p.join(temp.path, 'codex');
      final openCodeDir = p.join(temp.path, 'opencode');
      final codexCacheDir = p.join(temp.path, 'cache', 'codex');

      file('agy/alpha/SKILL.md', 'ok');
      file('codex/old-skill/SKILL.md', 'old');
      file('opencode/old-skill/SKILL.md', 'old');
      file('opencode/marketplace-skill/SKILL.md', 'keep');
      file('cache/codex/legacy/SKILL.md', 'legacy');

      final scan = await cleaner.scan(
        cursorSkillsDir: sourceDir,
        targetSkillDirs: {
          SkillTarget.codex: codexDir,
          SkillTarget.openCode: openCodeDir,
        },
        obsoleteCodexCacheDir: codexCacheDir,
      );

      final selected = scan.entries.where((e) => e.name == 'old-skill').toList();
      final result = await cleaner.deleteSelected(
        selectedEntries: selected,
        deleteObsoleteCodexCachePath: scan.obsoleteCodexCachePath,
      );

      expect(result.ok, isTrue);
      expect(result.deletedSkillCount, 1);
      expect(result.deletedDirectoryCount, 2);
      expect(result.deletedObsoleteCodexCache, isTrue);

      expect(Directory(p.join(codexDir, 'old-skill')).existsSync(), isFalse);
      expect(Directory(p.join(openCodeDir, 'old-skill')).existsSync(), isFalse);
      expect(Directory(p.join(openCodeDir, 'marketplace-skill')).existsSync(), isTrue);
      expect(Directory(codexCacheDir).existsSync(), isFalse);
    });
  });
}

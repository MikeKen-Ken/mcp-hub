import 'package:flutter_test/flutter_test.dart';
import 'package:mcp_hub/features/change_diff/line_diff_engine.dart';

void main() {
  group('LineDiffEngine', () {
    test('unchanged text produces no hunks and zero counts', () {
      final res = LineDiffEngine.diff('a\nb\nc\n', 'a\nb\nc\n');
      expect(res.hasChanges, isFalse);
      expect(res.addedLines, 0);
      expect(res.removedLines, 0);
      expect(res.hunks, isEmpty);
      expect(res.onlyLineEndingChanged, isFalse);
      expect(res.allLines.length, 3);
    });

    test('detects line-ending-only changes (CRLF vs LF)', () {
      final res = LineDiffEngine.diff('line1\r\nline2\r\n', 'line1\nline2\n');
      expect(res.onlyLineEndingChanged, isTrue);
      expect(res.onlyTrailingNewlineChanged, isFalse);
      expect(res.hasChanges, isFalse);
      expect(res.hunks, isEmpty);
    });

    test('detects trailing-newline-only changes without misattributing', () {
      final res = LineDiffEngine.diff('line1\nline2\n', 'line1\nline2');
      expect(res.onlyTrailingNewlineChanged, isTrue);
      expect(res.onlyLineEndingChanged, isFalse);
      expect(res.hasChanges, isFalse);
      expect(res.hunks, isEmpty);
      final patch = LineDiffEngine.toUnifiedPatch(
        displayPath: 'rule.mdc',
        result: res,
      );
      expect(patch, contains('Trailing newline changed'));
    });

    test('added-only and deleted-only texts compute line numbers cleanly', () {
      final added = LineDiffEngine.diff('', 'one\ntwo\n');
      expect(added.addedLines, 2);
      expect(added.removedLines, 0);
      expect(added.hunks.single.header, '@@ -0,0 +1,2 @@');

      final deleted = LineDiffEngine.diff('one\ntwo\n', '');
      expect(deleted.addedLines, 0);
      expect(deleted.removedLines, 2);
      expect(deleted.hunks.single.header, '@@ -1,2 +0,0 @@');
    });

    test('separates distant changes into distinct context hunks', () {
      final oldLines = [for (var i = 1; i <= 20; i++) 'line $i'];
      final newLines = List<String>.from(oldLines);
      newLines[1] = 'line 2 edited';
      newLines[17] = 'line 18 edited';

      final res = LineDiffEngine.diff(
        oldLines.join('\n'),
        newLines.join('\n'),
        contextLines: 2,
      );
      expect(res.addedLines, 2);
      expect(res.removedLines, 2);
      expect(res.hunks.length, 2);
      expect(res.hunks[0].oldStart, 1);
      expect(res.hunks[1].oldStart, 16);
    });

    test('buildSplitRows pairs consecutive removed/added runs side-by-side', () {
      final res = LineDiffEngine.diff(
        'keep\nold1\nold2\ntail',
        'keep\nnew1\ntail',
      );
      final rows = LineDiffEngine.buildSplitRows(res.allLines);
      expect(rows.length, 4);
      expect(rows[0].left?.text, 'keep');
      expect(rows[0].right?.text, 'keep');
      expect(rows[1].left?.text, 'old1');
      expect(rows[1].right?.text, 'new1');
      expect(rows[2].left?.text, 'old2');
      expect(rows[2].right, isNull);
      expect(rows[3].left?.text, 'tail');
      expect(rows[3].right?.text, 'tail');
    });

    test('toUnifiedPatch formats standard diff header and hunks', () {
      final res = LineDiffEngine.diff('a\nb\n', 'a\nc\n');
      final patch = LineDiffEngine.toUnifiedPatch(
        displayPath: 'my-skill/SKILL.md',
        result: res,
      );
      expect(patch, contains('--- a/my-skill/SKILL.md'));
      expect(patch, contains('+++ b/my-skill/SKILL.md'));
      expect(patch, contains('@@ -1,2 +1,2 @@'));
      expect(patch, contains('-b'));
      expect(patch, contains('+c'));
    });

    test('falls back gracefully with truncated flag above maxLines', () {
      final a = [for (var i = 0; i < 25; i++) 'a$i'].join('\n');
      final b = [for (var i = 0; i < 25; i++) 'b$i'].join('\n');
      final res = LineDiffEngine.diff(a, b, maxLines: 10);
      expect(res.truncated, isTrue);
      expect(res.removedLines, 25);
      expect(res.addedLines, 25);
    });
    test('falls back gracefully with maxEditDistance truncation guard', () {
      final a = [for (var i = 0; i < 15; i++) 'a$i'].join('\n');
      final b = [for (var i = 0; i < 15; i++) 'b$i'].join('\n');
      final res = LineDiffEngine.diff(a, b, maxEditDistance: 4);
      expect(res.truncated, isTrue);
      expect(res.removedLines, 15);
      expect(res.addedLines, 15);
    });
  });

  group('SecretMasker', () {
    test('masks JSON env maps and sensitive keys while preserving line count', () {
      const raw = '''{
  "servers": [
    {
      "id": "demo",
      "apiKey": "sk-live-12345",
      "env": {
        "OPENAI_API_KEY": "secret-val",
        "BASE_URL": "https://example.com"
      }
    }
  ]
}''';
      final masked = SecretMasker.maskSensitiveText('catalog.json', raw);
      expect(masked.split('\n').length, raw.split('\n').length);
      expect(masked, isNot(contains('sk-live-12345')));
      expect(masked, isNot(contains('secret-val')));
      expect(masked, isNot(contains('https://example.com')));
      expect(masked, contains('"id": "demo"'));
      expect(masked, contains(SecretMasker.maskPlaceholder));
    });

    test('masks YAML/TOML token fields without changing line count', () {
      const yaml = 'name: test\napi_token: "tok_abc_999"\nmode: local\n';
      final masked = SecretMasker.maskSensitiveText('config.yml', yaml);
      expect(masked.split('\n').length, yaml.split('\n').length);
      expect(masked, isNot(contains('tok_abc_999')));
      expect(masked, contains('mode: local'));
    });

    test('masks single-line compact JSON, escaped quotes, and env values containing }', () {
      const compact =
          '{"id":"x","apiKey":"sk-abc\\"123","env":{"FOO":"val}1","BAR":"val2"}}';
      final maskedCompact = SecretMasker.maskSensitiveText('catalog.json', compact);
      expect(maskedCompact.split('\n').length, 1);
      expect(maskedCompact, isNot(contains('sk-abc')));
      expect(maskedCompact, isNot(contains('val}1')));
      expect(maskedCompact, isNot(contains('val2')));
      expect(maskedCompact, contains('"id":"x"'));

      const multilineBrace = '''{
  "env": {
    "TEMPLATE": "a}b",
    "NEXT_SECRET": "must-hide"
  }
}''';
      final maskedBrace = SecretMasker.maskSensitiveText(
        'catalog.json',
        multilineBrace,
      );
      expect(maskedBrace.split('\n').length, multilineBrace.split('\n').length);
      expect(maskedBrace, isNot(contains('a}b')));
      expect(maskedBrace, isNot(contains('must-hide')));
    });

    test('masks 200+ repeated inline env blocks without losing accuracy', () {
      final blocks = [
        for (var i = 0; i < 220; i++)
          '{"id":"s$i","env":{"TOKEN":"sec_$i","URL":"https://k$i.example"}}',
      ];
      final raw = '[${blocks.join(',')}]';
      final masked = SecretMasker.maskSensitiveText('catalog.json', raw);
      expect(masked, isNot(contains('sec_0')));
      expect(masked, isNot(contains('sec_219')));
      expect(masked, contains('"id":"s0"'));
      expect(masked, contains('"id":"s219"'));
    });
  });
}

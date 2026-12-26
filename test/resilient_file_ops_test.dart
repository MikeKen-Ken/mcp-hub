import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:mcp_hub/common/resilient_file_ops.dart';
import 'package:mcp_hub/features/skill_sync/convert/cursor_to_codex_hooks_converter.dart';
import 'package:mcp_hub/features/skill_sync/convert/cursor_to_codex_skill_converter.dart';
import 'package:mcp_hub/features/skill_sync/convert/cursor_to_opencode_converter.dart';
import 'package:mcp_hub/features/skill_sync/cursor_hooks_bundle.dart';
import 'package:mcp_hub/features/skill_sync/skill_folder_copy.dart';
import 'package:path/path.dart' as p;

void main() {
  late Directory temp;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('resilient_file_ops_');
  });

  tearDown(() async {
    if (await temp.exists()) {
      await temp.delete(recursive: true);
    }
  });

  test('writeStringIfChanged 跳过内容一致的重复写入并在变化时更新', () async {
    final file = File(p.join(temp.path, 'sub', 'demo.txt'));
    expect(await ResilientFileOps.writeStringIfChanged(file, 'hello'), isTrue);
    final fixed = DateTime.utc(2025, 2, 3, 4, 5, 6);
    await file.setLastModified(fixed);

    expect(await ResilientFileOps.writeStringIfChanged(file, 'hello'), isFalse);
    expect((await file.lastModified()).toUtc(), fixed);

    expect(await ResilientFileOps.writeStringIfChanged(file, 'world'), isTrue);
    expect(await file.readAsString(), 'world');
  });

  test('withLockRetry 对瞬时 errno 32 重试并在非锁错误时立即失败', () async {
    var transientAttempts = 0;
    final res = await ResilientFileOps.withLockRetry(() async {
      transientAttempts += 1;
      if (transientAttempts < 3) {
        throw const FileSystemException(
          'Sharing violation',
          'locked.txt',
          OSError('busy', 32),
        );
      }
      return 'ok';
    }, delaysMs: const [1, 1, 1]);
    expect(res, 'ok');
    expect(transientAttempts, 3);

    var nonTransientAttempts = 0;
    await expectLater(
      ResilientFileOps.withLockRetry(() async {
        nonTransientAttempts += 1;
        throw const FileSystemException(
          'Missing',
          'missing.txt',
          OSError('enoent', 2),
        );
      }, delaysMs: const [1, 1, 1]),
      throwsA(isA<FileSystemException>()),
    );
    expect(nonTransientAttempts, 1);
  });

  test('mirrorContentsExcludingRoot 在复制与清理阶段都跳过指定的根条目', () async {
    final src = Directory(p.join(temp.path, 'src'))..createSync();
    final dst = Directory(p.join(temp.path, 'dst'))..createSync();

    await File(p.join(src.path, 'SKILL.md')).writeAsString('source-skill');
    await File(p.join(src.path, 'notes.md')).writeAsString('notes');

    final convertedSkill = File(p.join(dst.path, 'SKILL.md'))
      ..writeAsStringSync('converted-skill');
    final staleFile = File(p.join(dst.path, 'stale.md'))
      ..writeAsStringSync('old');

    final res = await const SkillFolderCopy().mirrorContentsExcludingRoot(
      sourceDir: src.path,
      targetDir: dst.path,
      skipRootNames: const {'SKILL.md'},
    );

    expect(res.copiedFiles, 1);
    expect(res.deletedEntries, 1);
    expect(await convertedSkill.readAsString(), 'converted-skill');
    expect(await staleFile.exists(), isFalse);
    expect(await File(p.join(dst.path, 'notes.md')).readAsString(), 'notes');
  });

  test('Codex / OpenCode Skill 与 Codex hooks.json 二次转换相同内容时不重写生成文件', () async {
    final srcRoot = Directory(p.join(temp.path, 'agy_skills'))..createSync();
    final skillDir = Directory(p.join(srcRoot.path, 'demo-skill'))..createSync();
    await File(p.join(skillDir.path, 'SKILL.md')).writeAsString(
      '---\nname: demo-skill\ndescription: Demo skill for testing idempotency\n---\n\n# Demo\n',
    );
    await File(p.join(skillDir.path, 'helper.txt')).writeAsString('hi');

    final agyCfg = Directory(p.join(temp.path, 'agy_cfg'))..createSync();
    await File(p.join(agyCfg.path, 'hooks.json')).writeAsString(
      '{"safety-guard":{"enabled":true,"PreToolUse":[{"matcher":"run_command","hooks":[{"type":"command","command":"node ./hooks/guard.mjs","timeout":5}]}]}}',
    );

    final codexOut = p.join(temp.path, 'codex_skills');
    final codexCfg = p.join(temp.path, 'codex_cfg');
    final openCodeOut = p.join(temp.path, 'opencode_skills');

    await const CursorToCodexSkillConverter().convertAll(
      cursorSkillsDir: srcRoot.path,
      codexSkillsDir: codexOut,
    );
    await const CursorToOpenCodeConverter().convertSkills(
      sourceDir: srcRoot.path,
      targetDir: openCodeOut,
    );
    await const CursorToCodexHooksConverter().convertAll(
      cursor: CursorHooksLayout(configDirectory: agyCfg.path),
      codex: CursorHooksLayout(configDirectory: codexCfg),
    );

    final fixed = DateTime.utc(2025, 3, 4, 5, 6, 7);
    final trackedFiles = [
      File(p.join(codexOut, 'demo-skill', 'agents', 'openai.yaml')),
      File(p.join(openCodeOut, 'demo-skill', 'SKILL.md')),
      File(p.join(openCodeOut, 'demo-skill', 'helper.txt')),
      File(p.join(codexCfg, 'hooks.json')),
    ];
    for (final f in trackedFiles) {
      expect(await f.exists(), isTrue, reason: 'missing ${f.path}');
      await f.setLastModified(fixed);
    }

    await const CursorToCodexSkillConverter().convertAll(
      cursorSkillsDir: srcRoot.path,
      codexSkillsDir: codexOut,
    );
    await const CursorToOpenCodeConverter().convertSkills(
      sourceDir: srcRoot.path,
      targetDir: openCodeOut,
    );
    await const CursorToCodexHooksConverter().convertAll(
      cursor: CursorHooksLayout(configDirectory: agyCfg.path),
      codex: CursorHooksLayout(configDirectory: codexCfg),
    );

    for (final f in trackedFiles) {
      expect(
        (await f.lastModified()).toUtc(),
        fixed,
        reason: 'unexpected rewrite on ${f.path}',
      );
    }
  });

  test('writeStringAtomic 与 writeBytesAtomic 保留 .bak 且不残留 .tmp', () async {
    final file = File(p.join(temp.path, 'atomic', 'catalog.json'));
    await ResilientFileOps.writeStringAtomic(file, '{"v":1}', keepBackup: true);
    expect(await file.readAsString(), '{"v":1}');

    await ResilientFileOps.writeStringAtomic(file, '{"v":2}', keepBackup: true);
    expect(await file.readAsString(), '{"v":2}');
    expect(await File('${file.path}.bak').readAsString(), '{"v":1}');

    final leftovers = file.parent
        .listSync()
        .where((e) => e.path.endsWith('.tmp') || e.path.endsWith('.old'))
        .toList();
    expect(leftovers, isEmpty);
  });

  test('assertNoSymlinkBetween 放行合法子路径并拒绝越界路径', () async {
    final root = Directory(p.join(temp.path, 'safe_root'))..createSync();
    final nested = File(p.join(root.path, 'sub', 'ok.txt'))
      ..createSync(recursive: true);

    await ResilientFileOps.assertNoSymlinkBetween(
      rootDir: root.path,
      targetPath: nested.path,
    );

    final outside = p.join(temp.path, 'other', 'evil.txt');
    await expectLater(
      ResilientFileOps.assertNoSymlinkBetween(
        rootDir: root.path,
        targetPath: outside,
      ),
      throwsFormatException,
    );
  });

  test('P1-01 filesEqual 与 filesEqualSync 在超过 64 KB 时分块比对准确', () async {
    final baseBytes = Uint8List.fromList(
      List<int>.generate(160 * 1024, (i) => i & 0xff),
    );
    final fileA = File(p.join(temp.path, 'big_a.bin'))
      ..writeAsBytesSync(baseBytes);
    final fileSame = File(p.join(temp.path, 'big_same.bin'))
      ..writeAsBytesSync(baseBytes);

    final diffHead = Uint8List.fromList(baseBytes)..[0] ^= 0xff;
    final fileHead = File(p.join(temp.path, 'big_head.bin'))
      ..writeAsBytesSync(diffHead);

    final diffTail = Uint8List.fromList(baseBytes)..[baseBytes.length - 1] ^= 0xff;
    final fileTail = File(p.join(temp.path, 'big_tail.bin'))
      ..writeAsBytesSync(diffTail);

    expect(await ResilientFileOps.filesEqual(fileA, fileSame), isTrue);
    expect(ResilientFileOps.filesEqualSync(fileA, fileSame), isTrue);
    expect(await ResilientFileOps.filesEqual(fileA, fileHead), isFalse);
    expect(ResilientFileOps.filesEqualSync(fileA, fileHead), isFalse);
    expect(await ResilientFileOps.filesEqual(fileA, fileTail), isFalse);
    expect(ResilientFileOps.filesEqualSync(fileA, fileTail), isFalse);
  });
}

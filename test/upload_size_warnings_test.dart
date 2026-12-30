import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mcp_hub/webdav/upload_size_warnings.dart';
import 'package:mcp_hub/webdav/webdav_config.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  final config = WebDavConfig.empty.copyWith(
    serverUrl: 'https://dav.example.com',
    username: 'user',
    remotePath: '/one',
  );
  setUp(() => SharedPreferences.setMockInitialValues({}));

  Future<String> send(
    int n, {
    WebDavConfig? target,
    String name = 'prefs.json',
    bool success = true,
  }) async {
    final warnings = UploadSizeWarnings();
    await warnings.run(() async {
      final commit = await UploadSizeWarnings.prepare(
        target ?? config,
        name,
        Uint8List(n),
      );
      if (success) await commit();
    });
    return warnings.prependTo('');
  }

  test('strict decimal 10 MB, even without any baseline', () async {
    expect(await send(10000000), isEmpty);
    expect(await send(10000001, name: 'first.json'), contains('10 MB'));
    expect(await send(10000001), contains('10 MB'));
  });
  test(
    'strict >3x, scoped to package and account, failed attempts never count',
    () async {
      expect(await send(100), isEmpty);
      expect(await send(300, success: false), isEmpty);
      expect(await send(301, success: false), contains('prefs.json'));
      expect(
        await send(301, target: config.copyWith(username: 'other')),
        isEmpty,
      );
      expect(
        await send(301, target: config.copyWith(remotePath: '/two')),
        isEmpty,
      );
      expect(await send(301, name: 'other.json'), isEmpty);
      expect(await send(301), contains('100 B → 301 B'));
      expect(await send(301), isEmpty);
    },
  );
  test(
    'only outer scope reports parallel uploads, top three by compressed bytes',
    () async {
      final outer = UploadSizeWarnings();
      final nested = UploadSizeWarnings();
      final archive = Archive();
      for (var i = 1; i <= 4; i++) {
        final bytes = Uint8List.fromList(List.generate(i * 50, (j) => j));
        archive.addFile(ArchiveFile('plugin/file$i.bin', bytes.length, bytes));
      }
      final zip = ZipEncoder().encodeBytes(archive);
      await outer.run(
        () => nested.run(() async {
          await Future.wait(
            ['a.zip', 'b.zip'].map((name) async {
              final seed = await UploadSizeWarnings.prepare(
                config,
                name,
                Uint8List(1),
              );
              await seed();
              await UploadSizeWarnings.prepare(config, name, zip);
            }),
          );
        }),
      );
      final result = outer.prependTo('ok');
      expect(nested.isEmpty, isTrue);
      expect(result, startsWith('⚠'));
      expect(result, contains('a.zip'));
      expect(result, contains('b.zip'));
      expect(result, contains('plugin/file4.bin'));
      expect(result, isNot(contains('file1.bin')));
      expect(result, endsWith('ok'));
      expect(
        (await SharedPreferences.getInstance()).getKeys().join(),
        isNot(contains('plugin')),
      );
    },
  );
}

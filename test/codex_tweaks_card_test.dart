import 'dart:io';
import 'package:mcp_hub/features/hub_configuration/widgets/hub_configuration_bulk_card.dart';
import 'package:mcp_hub/models/mcp_server_entry.dart';
import 'package:mcp_hub/models/mcp_transport.dart';
import 'dart:ui' as ui;
import 'dart:convert';
import 'package:archive/archive.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mcp_hub/controllers/hub_controller.dart';
import 'package:mcp_hub/features/codex_tweaks/codex_tweaks_card.dart';
import 'package:mcp_hub/features/codex_tweaks/codex_tweaks_sync.dart';
import 'package:mcp_hub/webdav/webdav_config.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';

class MemorySync extends CodexTweaksSync {
  MemorySync(this.active) : super(Directory('Codex Tweaks'));
  @override
  Future<List<CodexTweaksSync>> discover({WebDavConfig? remoteConfig}) async =>
      [this];
  CodexPackage? active;
  CodexPackage? cloud;
  int uploads = 0, applies = 0;
  @override
  Future<CodexPackage?> local() async => active;
  @override
  Future<CodexPackage?> remote(WebDavConfig config) async => cloud;
  @override
  Future<void> upload(
    WebDavConfig config,
    CodexPackage source,
    String? expectedRemote, {
    Future<void> Function()? beforeReadback,
  }) async {
    uploads++;
    cloud = source;
    await beforeReadback?.call();
  }

  @override
  Future<String?> apply(CodexPackage source, String? expectedLocal) async {
    applies++;
    active = source;
    return null;
  }
}

class PreviewHub extends HubController {
  PreviewHub() : super(initiallyLoading: false);
  String? saved;
  @override
  List<McpServerEntry> get servers => [
    McpServerEntry(
      id: 'demo',
      name: 'Example',
      transport: McpTransport.stdio,
      envNames: const ['API_KEY'],
      env: saved == null ? {} : {'API_KEY': saved!},
    ),
  ];
  @override
  Future<void> saveLocalVariable(String id, String key, String value) async {
    saved = value;
    notifyListeners();
  }
}

void main() {
  testWidgets(
    'ct-ken: cancel, explicit upload, identical, download and narrow layout',
    (tester) async {
      final hub = PreviewHub();
      addTearDown(hub.dispose);
      final zip = Archive();
      for (final name in [
        'package.json',
        'src/index.js',
        'src/node.js',
        'src/style.css',
      ]) {
        final bytes = utf8.encode(
          name == 'package.json'
              ? jsonEncode({
                  'name': 'ct-ken',
                  'version': '0.15.3',
                  'codexTweaks': {
                    'apiVersion': 3,
                    'entrypoints': {
                      'renderer': 'src/index.js',
                      'node': 'src/node.js',
                    },
                  },
                })
              : 'fixture',
        );
        zip.addFile(ArchiveFile(name, bytes.length, bytes));
      }
      var sample = CodexPackage.unpack(ZipEncoder().encodeBytes(zip));
      final evidence = Platform.environment['CTKEN_TEST_EVIDENCE'];
      if (evidence != null) {
        await tester.runAsync(() async {
          final font = File(
            p.join(Platform.environment['SystemRoot']!, 'Fonts', 'msyh.ttc'),
          );
          final loader = FontLoader('QA')
            ..addFont(
              Future.value(ByteData.sublistView(await font.readAsBytes())),
            );
          await loader.load();
          final real = (await CodexTweaksSync(
            CodexTweaksSync.windowsRoot()!,
          ).local())!;
          sample = CodexPackage.unpack(real.zip());
          expect(sample.fingerprint, real.fingerprint);
          expect(sample.count, 14);
        });
      }
      final service = MemorySync(sample);
      final boundary = GlobalKey();
      Future<void> capture(String name) async {
        if (evidence == null) return;
        await tester.runAsync(() async {
          final image =
              await (boundary.currentContext!.findRenderObject()
                      as RenderRepaintBoundary)
                  .toImage(pixelRatio: 1.5);
          final data = await image.toByteData(format: ui.ImageByteFormat.png);
          await File(
            p.join(evidence, '$name.png'),
          ).writeAsBytes(data!.buffer.asUint8List());
          image.dispose();
        });
      }

      Future<void> render(double width, {bool bulk = false}) async {
        await tester.pumpWidget(
          ChangeNotifierProvider<HubController>.value(
            value: hub,
            child: MaterialApp(
              theme: ThemeData(fontFamily: evidence == null ? null : 'QA'),
              home: Scaffold(
                body: SingleChildScrollView(
                  child: SizedBox(
                    width: width,
                    child: RepaintBoundary(
                      key: boundary,
                      child: bulk
                          ? const HubConfigurationBulkCard()
                          : CodexTweaksCard(sync: service),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      }

      await render(660);
      expect(find.textContaining('WebDAV'), findsOneWidget);
      hub.webDavConfig = WebDavConfig.empty.copyWith(
        enabled: true,
        serverUrl: 'https://example.invalid',
        username: 'local',
        password: 'test',
      );
      await render(660);
      await capture('card');
      Future<void> tap(Finder f) async {
        await tester.tap(f);
        await tester.pumpAndSettle();
      }

      await tap(find.text('上传到云端'));
      expect(find.byType(AlertDialog), findsOneWidget);
      await tap(find.text('取消'));
      expect(service.uploads, 0);
      await tap(find.text('上传到云端'));
      await tap(find.widgetWithText(FilledButton, '上传到云端'));
      expect(service.uploads, 1);
      await tap(find.text('下载并应用'));
      expect(service.applies, 0);
      expect(find.textContaining('两端内容相同'), findsWidgets);
      service.active = null;
      await tap(find.byTooltip('刷新本机版本'));
      await tap(find.text('下载并应用'));
      await tap(find.widgetWithText(FilledButton, '下载并应用'));
      expect(service.applies, 1);
      expect(service.active?.fingerprint, sample.fingerprint);
      await render(360);
      await capture('narrow');
      await render(660, bulk: true);
      await capture('bulk');
      final missing = find.textContaining('API_KEY');
      expect(missing, findsOneWidget);
      await tester.ensureVisible(missing);
      await tester.pumpAndSettle();
      await tap(missing);
      expect(
        tester.widget<TextField>(find.byType(TextField)).obscureText,
        true,
      );
      await tester.enterText(find.byType(TextField), 'fixture');
      await tap(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.byType(TextButton),
        ),
      );
      expect(hub.saved, isNull);
      await tap(missing);
      await tester.enterText(find.byType(TextField), 'saved-locally');
      await tap(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.byType(FilledButton),
        ),
      );
      expect(hub.saved, 'saved-locally');
      expect(missing, findsNothing);
    },
  );
}

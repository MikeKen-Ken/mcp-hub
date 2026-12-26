import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mcp_hub/common/agent_platforms.dart';
import 'package:mcp_hub/features/skill_sync/agent_resource_kind.dart';
import 'package:mcp_hub/services/platform_formats_exporter.dart';
import 'package:path/path.dart' as p;

void main() {
  group('PlatformFormatsExporter', () {
    test('covers every AgentPlatformId and matches capability registry', () {
      final doc = PlatformFormatsExporter.buildDocument(appVersion: '0.1.70');
      expect(doc['schema_version'], PlatformFormatsExporter.schemaVersion);
      expect(doc['app_version'], '0.1.70');
      expect(doc['primary_source'], AgentPlatforms.antigravity.wireName);
      expect(doc['remote_repo'], PlatformFormatsExporter.remoteRepoUrl);

      final platforms = doc['platforms'] as Map<String, Object?>;
      expect(
        platforms.keys.toSet(),
        AgentPlatformId.values.map((id) => AgentPlatforms.of(id).wireName).toSet(),
      );

      for (final def in AgentPlatforms.all) {
        final entry = platforms[def.wireName] as Map<String, Object?>;
        expect(entry['label'], def.label);

        final mcp = entry['mcp'] as Map<String, Object?>;
        expect(mcp['supported'], def.supportsMcpConfigure, reason: def.wireName);
        if (def.supportsMcpConfigure) {
          expect(mcp['format'], def.mcpConfig!.format.name);
          expect(mcp['path'], isA<String>());
          expect((mcp['path'] as String).isNotEmpty, isTrue);
        }

        final resources = entry['resources'] as Map<String, Object?>;
        for (final kind in AgentResourceKind.values) {
          final res = resources[kind.wireName] as Map<String, Object?>;
          final status = res['status'] as String;
          if (def.id == AgentPlatformId.antigravity) {
            final expectedPrimary = kind != AgentResourceKind.command;
            expect(
              status == 'primary_source',
              expectedPrimary,
              reason: '${def.wireName}.${kind.wireName}',
            );
          } else {
            expect(
              status == 'supported',
              kind.canConvertTo(def.id),
              reason: '${def.wireName}.${kind.wireName}',
            );
            if (kind.canConvertTo(def.id)) {
              expect(
                res['path'],
                isA<String>(),
                reason: 'missing path for ${def.wireName}.${kind.wireName}',
              );
            }
          }
        }
      }
    });

    test('all declared adapter_files exist in repository', () {
      final doc = PlatformFormatsExporter.buildDocument(appVersion: '0.1.70');
      final platforms = doc['platforms'] as Map<String, Object?>;
      for (final entry in platforms.entries) {
        final map = entry.value as Map<String, Object?>;
        final files = (map['adapter_files'] as List).cast<String>();
        expect(files, isNotEmpty, reason: entry.key);
        for (final rel in files) {
          expect(
            File(rel).existsSync(),
            isTrue,
            reason: 'Missing adapter file $rel declared for ${entry.key}',
          );
        }
        final platformDef = AgentPlatforms.all.firstWhere(
          (p) => p.wireName == entry.key,
        );
        if (platformDef.supportsMcpConfigure) {
          expect(
            files,
            contains('lib/services/mcp_client_config.dart'),
            reason: 'MCP configurable platform ${entry.key} must list mcp_client_config.dart',
          );
        }
      }
    });

    test('serialized JSON uses portable paths without host username', () {
      final raw = PlatformFormatsExporter.encodeDocument(appVersion: '0.1.70');
      final decoded = jsonDecode(raw) as Map<String, dynamic>;
      expect(decoded['platforms'], isA<Map<String, dynamic>>());
      expect(raw, isNot(contains(r'C:\Users\')));
      expect(raw, isNot(contains('/Users/')));
      final user = Platform.environment['USERNAME'] ?? Platform.environment['USER'];
      if (user != null && user.length >= 4) {
        expect(raw, isNot(contains(user)));
      }
    });

    test('export writes once and skips unchanged rewrites', () async {
      final tmp = await Directory.systemTemp.createTemp('platform_formats_test_');
      addTearDown(() async {
        if (await tmp.exists()) {
          await tmp.delete(recursive: true);
        }
      });

      final target = p.join(tmp.path, 'platform-formats.json');
      final wroteFirst = await PlatformFormatsExporter.export(
        outputPath: target,
        appVersion: '0.1.70',
      );
      expect(wroteFirst, isTrue);
      expect(File(target).existsSync(), isTrue);

      final wroteSecond = await PlatformFormatsExporter.export(
        outputPath: target,
        appVersion: '0.1.70',
      );
      expect(wroteSecond, isFalse);

      final wroteUpdated = await PlatformFormatsExporter.export(
        outputPath: target,
        appVersion: '0.1.71',
      );
      expect(wroteUpdated, isTrue);
      final parsed =
          jsonDecode(await File(target).readAsString()) as Map<String, dynamic>;
      expect(parsed['app_version'], '0.1.71');
    });
  });
}

import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import '../../common/app_locale.dart';
import '../../webdav/webdav_config.dart';
import '../../webdav/webdav_zip_paths.dart';
import '../../webdav/webdav_zip_transfer.dart';
import '../codex_tweaks/codex_tweaks_sync.dart';
import 'client_resources.dart';
import 'hub_configuration_result.dart';
import 'tray_settings.dart';

class PortableSync {
  PortableSync({
    required this.transfer,
    required this.clients,
    required this.capture,
    required this.restore,
    this.tweaks,
    this.hasCodex = TraySettings.installed,
    this.readAppearance = TraySettings.readAppearance,
    this.writeAppearance = TraySettings.writeAppearance,
    this.tray = TraySettings.tray,
  });
  final WebDavZipTransfer transfer;
  final ClientResources clients;
  final Future<Map<String, dynamic>> Function() capture;
  final Future<void> Function(Map data) restore;
  final CodexTweaksSync? tweaks;
  final Future<bool> Function() hasCodex;
  final Future<Map?> Function() readAppearance;
  final Future<void> Function(Map data) writeAppearance;
  final Future<String> Function({bool? apply}) tray;

  Future<HubConfigurationResult> run(
    WebDavConfig config,
    bool upload,
    HubConfigurationResult base,
  ) async {
    final client = transfer.clientFor(config);
    if (!config.enabled || client == null) return base;
    final root = WebDavZipPaths.remoteRoot(config);
    final notes = [base.message];
    var failed = false, done = 0, files = 0;
    Future<Uint8List?> get(String name) =>
        transfer.downloadBytes(client: client, remotePath: '$root/$name');
    Future<void> put(String name, Uint8List bytes) async {
      final remotePath = '$root/$name';
      await transfer.uploadBytes(
        client: client,
        remotePath: remotePath,
        bytes: bytes,
      );
      final stat = await transfer.readRemoteStat(
        client: client,
        remotePath: remotePath,
        forceRefresh: true,
      );
      final remoteSize = stat?.size;
      if (remoteSize != null && (remoteSize > 0 || bytes.isEmpty)) {
        if (remoteSize != bytes.length) {
          throw const FormatException('Readback mismatch');
        }
        return;
      }
      if (bytes.length <= 2 * 1024 * 1024) {
        if (!listEquals(bytes, await get(name))) {
          throw const FormatException('Readback mismatch');
        }
      }
    }

    String formatError(Object e) {
      if (e is FileSystemException) {
        final code = e.osError?.errorCode;
        if (code != null) return '${e.runtimeType}, code $code';
      }
      return '${e.runtimeType}';
    }

    Future<void> part(String label, Future<int?> Function() work) async {
      try {
        final count = await work();
        if (count == null) return;
        done++;
        files += count;
        notes.add('$label ✓ ($count)');
      } catch (e) {
        failed = true;
        notes.add('$label × (${formatError(e)})');
      }
    }

    Future<Map?> read(String name) async {
      final raw = await get(name);
      if (raw == null) return null;
      if (raw.length > 2 * 1024 * 1024) {
        throw const FormatException('Settings too large');
      }
      final json = jsonDecode(utf8.decode(raw));
      if (json is! Map || json['schema'] != 1) {
        throw const FormatException('Unknown settings');
      }
      return json;
    }

    Future<void> write(String name, Map data) =>
        put(name, utf8.encode(jsonEncode({...data, 'schema': 1})));

    await part(tr('Hub 偏好', 'Hub preferences'), () async {
      const path = 'hub-preferences-v1.json';
      if (upload) {
        final data = await capture();
        await write(path, {'ui': data['ui']});
        if (base.catalogOk && (data['servers'] as Map).isNotEmpty) {
          await write('mcp-options-v1.json', {'servers': data['servers']});
        }
      } else {
        final data = await read(path);
        final options = base.catalogOk
            ? await read('mcp-options-v1.json')
            : null;
        if (data == null && options == null) return null;
        await restore({'ui': data?['ui'], 'servers': options?['servers']});
      }
      return 1;
    });
    await part(tr('客户端资源', 'Client resources'), () async {
      const path = 'client-resources-v1.zip';
      if (upload) {
        final local = await clients.collect();
        if (local.isEmpty) return null;
        final previous = await get(path);
        final packed = await clients.packAsync(local, previous);
        if (!listEquals(previous, packed)) await put(path, packed);
        return local.length;
      }
      final bytes = await get(path);
      return bytes == null ? null : clients.restore(bytes);
    });
    if (tweaks != null) {
      if (!await hasCodex()) {
        notes.add(
          tr('未检测到 Codex，已跳过插件和托盘', 'Codex absent, skipped tweaks and tray'),
        );
      } else {
        try {
          final packages = await tweaks!.discover(
            remoteConfig: upload ? null : config,
          );
          for (final sync in packages) {
            await part('Codex Tweaks · ${sync.id}', () async {
              final local = await sync.local();
              if (upload && local == null) return null;
              final remote = await sync.remote(config);
              if (!upload && remote == null) {
                if (sync.id != 'ct-ken') throw const CodexSyncConflict();
                return null;
              }
              if (local?.fingerprint != remote?.fingerprint) {
                if (upload) {
                  await sync.upload(config, local!, remote?.fingerprint);
                } else {
                  await sync.apply(remote!, local?.fingerprint);
                }
              }
              return (upload ? local! : remote!).count;
            });
          }
        } catch (e) {
          failed = true;
          notes.add('Codex Tweaks × (${formatError(e)})');
        }
        await part(tr('外观和托盘', 'Appearance and tray'), () async {
          const path = 'codex-preferences-v1.json';
          if (upload) {
            final appearance = await readAppearance();
            final mode = await tray();
            if (appearance != null || mode == 'tray' || mode == 'off') {
              final old = appearance == null ? await read(path) : null;
              final oldAppearance = old?['appearance'];
              await write(path, {
                'appearance': TraySettings.clean(
                  appearance ??
                      (oldAppearance is Map
                          ? oldAppearance
                          : const <String, dynamic>{}),
                ),
                if (mode == 'tray' || mode == 'off') 'tray': mode == 'tray',
              });
            }
          } else {
            final data = await read(path);
            final remoteAppearance = data?['appearance'];
            if (remoteAppearance is Map) {
              await writeAppearance(TraySettings.clean(remoteAppearance));
            }
            final traySetting = data?['tray'];
            if (traySetting is bool) {
              final mode = await tray(apply: traySetting);
              if (mode == 'removed') {
                notes.add(tr('已关闭 Hub 托盘登录启动', 'Hub tray startup disabled'));
              }
              if (mode == 'missing') {
                failed = true;
                notes.add(
                  tr('缺少随附的 CodexTray 目录', 'Missing bundled CodexTray'),
                );
              }
              if (mode == 'created') {
                notes.add(tr('已设置下次登录启动托盘', 'Tray enabled for next sign-in'));
              }
              if (mode == 'existing') {
                notes.add(tr('已保留原启动项', 'Existing startup entry preserved'));
              }
            }
            notes.add(tr('请在加载器中检查插件授权', 'Check permissions in the loader'));
          }
          return null;
        });
      }
    }
    final ok = base.ok && !failed;
    return HubConfigurationResult(
      ok: ok,
      catalogOk: base.catalogOk,
      partial: !ok && (base.ok || base.partial || done > 0),
      message: notes.join('\n'),
      pulledFiles: base.pulledFiles + (upload ? 0 : files),
      pushedFiles: base.pushedFiles + (upload ? files : 0),
      packageCount: base.packageCount + done,
    );
  }
}

import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import '../../common/app_locale.dart';
import '../../webdav/upload_size_warnings.dart';
import '../../webdav/package_sync_state_store.dart';
import '../../webdav/webdav_config.dart';
import '../../webdav/webdav_zip_paths.dart';
import '../../webdav/webdav_zip_transfer.dart';
import '../../webdav/zip_directory_codec.dart';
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
    this.syncStates,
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
  final PackageSyncStateStore? syncStates;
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
    final warnings = UploadSizeWarnings();
    final scope = PackageSyncStateStore.scopeFor(config);
    final clock = Stopwatch()..start();
    Map<String, RemoteFileStat> index = const {};
    if (upload && syncStates != null) {
      try {
        index = await transfer.listRemoteDir(
          client: client,
          dir: root,
          forceRefresh: true,
        );
      } catch (_) {
        // Directory metadata is optional. Fall back to normal content checks.
      }
    }
    final indexMs = clock.elapsedMilliseconds;
    var hits = 0;
    String? strongTag(RemoteFileStat? stat) {
      final tag = stat?.eTag?.trim();
      if (tag == null ||
          tag.length < 3 ||
          !tag.startsWith('"') ||
          !tag.endsWith('"')) {
        return null;
      }
      return tag;
    }

    bool unchanged(String name, String hash) {
      final saved = syncStates?.get('portable/$name');
      final tag = strongTag(index[name]);
      if (tag == null ||
          saved?.configScope != scope ||
          saved?.lastUploadedHash != hash ||
          saved?.remoteFingerprint != tag) {
        return false;
      }
      hits++;
      return true;
    }

    Future<void> remember(
      String name,
      String hash,
      RemoteFileStat? stat,
    ) async {
      final tag = strongTag(stat);
      if (tag == null || syncStates == null) return;
      await syncStates!.save(
        'portable/$name',
        PackageSyncState(
          configScope: scope,
          lastUploadedHash: hash,
          remoteFingerprint: tag,
        ),
      );
    }

    var failed = false, done = 0, files = 0;
    Future<Uint8List?> get(String name) =>
        transfer.downloadBytes(client: client, remotePath: '$root/$name');
    Future<void> put(String name, Uint8List bytes, String hash) async {
      final remotePath = '$root/$name';
      final saveSize = await UploadSizeWarnings.prepare(
        config,
        remotePath,
        bytes,
      );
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
      if (remoteSize != null && remoteSize > 0 && remoteSize != bytes.length) {
        throw const FormatException('Readback mismatch');
      }
      // A matching size alone cannot establish a cached content identity.
      final cacheable = syncStates != null && strongTag(stat) != null;
      if (cacheable ||
          ((remoteSize == null || remoteSize == 0) &&
              bytes.length <= 2 * 1024 * 1024)) {
        if (!listEquals(bytes, await get(name))) {
          throw const FormatException('Readback mismatch');
        }
        await remember(name, hash, stat);
      }
      await saveSize();
    }

    String formatError(Object e) {
      if (e is FileSystemException) {
        final code = e.osError?.errorCode;
        if (code != null) return '${e.runtimeType}, code $code';
      }
      return '${e.runtimeType}';
    }

    Future<void> part(String label, Future<int?> Function() work) async {
      final timer = Stopwatch()..start();
      try {
        final count = await warnings.run(work);
        if (count == null) return;
        done++;
        files += count;
        final elapsed = upload ? ' · ${timer.elapsedMilliseconds} ms' : '';
        final status = upload && count == 0 ? tr('无变化', 'unchanged') : '$count';
        notes.add('$label ✓ ($status)$elapsed');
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

    Future<bool> write(String name, Map data) async {
      final bytes = utf8.encode(jsonEncode({...data, 'schema': 1}));
      final hash = sha256.convert(bytes).toString();
      if (unchanged(name, hash)) return false;
      await put(name, bytes, hash);
      return true;
    }

    final preferences = part(tr('Hub 偏好', 'Hub preferences'), () async {
      const path = 'hub-preferences-v1.json';
      if (upload) {
        final data = await capture();
        var written = await write(path, {'ui': data['ui']});
        if (base.catalogOk && (data['servers'] as Map).isNotEmpty) {
          final options = await write('mcp-options-v1.json', {
            'servers': data['servers'],
          });
          written = written || options;
        }
        return written ? 1 : 0;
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
    if (!upload) await preferences;
    final resources = part(tr('客户端资源', 'Client resources'), () async {
      const path = 'client-resources-v1.zip';
      if (upload) {
        final local = await clients.collect();
        if (local.isEmpty) return null;
        final hash = await const ZipDirectoryCodec().computeEntriesHash([
          for (final e in local.entries)
            ZipSourceEntry(relativePath: e.key, bytes: e.value),
        ]);
        if (unchanged(path, hash)) return 0;
        final previous = await get(path);
        final packed = await clients.packAsync(local, previous);
        if (listEquals(previous, packed)) {
          await remember(path, hash, index[path]);
          return 0;
        }
        await put(path, packed, hash);
        return local.length;
      }
      final bytes = await get(path);
      return bytes == null ? null : clients.restore(bytes);
    });
    await Future.wait([preferences, resources]);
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
          Future<void> syncOne(CodexTweaksSync sync) async {
            await part('Codex Tweaks · ${sync.id}', () async {
              final local = await sync.local();
              if (upload && local == null) return null;
              final name = 'codex-tweaks-${sync.id}.zip';
              if (upload && unchanged(name, local!.fingerprint)) return 0;
              final remote = await sync.remote(config);
              if (!upload && remote == null) {
                if (sync.id != 'ct-ken') throw const CodexSyncConflict();
                return null;
              }
              if (local?.fingerprint != remote?.fingerprint) {
                if (upload) {
                  RemoteFileStat? written;
                  await sync.upload(
                    config,
                    local!,
                    remote?.fingerprint,
                    beforeReadback: syncStates == null
                        ? null
                        : () async {
                            try {
                              written = await transfer.readRemoteStat(
                                client: client,
                                remotePath: '$root/$name',
                                forceRefresh: true,
                              );
                            } catch (_) {
                              // Still verify the ZIP even without a usable ETag.
                            }
                          },
                  );
                  await remember(name, local.fingerprint, written);
                } else {
                  await sync.apply(remote!, local?.fingerprint);
                }
              } else if (upload) {
                await remember(name, local!.fingerprint, index[name]);
                return 0;
              }
              return (upload ? local! : remote!).count;
            });
          }

          final width = upload ? 3 : 1;
          for (var i = 0; i < packages.length; i += width) {
            await Future.wait(packages.skip(i).take(width).map(syncOne));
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
    if (upload) {
      notes.add(
        tr(
          '远端索引 $indexMs ms，跳过 $hits 项，附加同步 ${clock.elapsedMilliseconds} ms',
          'Index $indexMs ms, $hits skipped, portable sync ${clock.elapsedMilliseconds} ms',
        ),
      );
    }
    final ok = base.ok && !failed;
    return HubConfigurationResult(
      ok: ok,
      catalogOk: base.catalogOk,
      partial: !ok && (base.ok || base.partial || done > 0),
      message: warnings.prependTo(notes.join('\n')),
      pulledFiles: base.pulledFiles + (upload ? 0 : files),
      pushedFiles: base.pushedFiles + (upload ? files : 0),
      packageCount: base.packageCount + done,
    );
  }
}

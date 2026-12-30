import 'dart:async';
import 'dart:convert';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../common/app_locale.dart';
import 'package_sync_state_store.dart';
import 'webdav_config.dart';

/// The outermost sync owns diagnostics, including concurrent uploads and retries.
class UploadSizeWarnings {
  static final _zoneKey = Object();
  final _messages = <String, String>{};

  Future<T> run<T>(Future<T> Function() work) => Zone.current[_zoneKey] != null
      ? work()
      : runZoned(work, zoneValues: {_zoneKey: this});

  String prependTo(String message) =>
      isEmpty ? message : [..._messages.values, message].join('\n');

  bool get isEmpty => _messages.isEmpty;

  static const limit = 10000000; // Decimal MB, measured on the wire.

  static String _size(int n) => n >= 1000000
      ? '${(n / 1000000).toStringAsFixed(2)} MB'
      : n >= 1000
      ? '${(n / 1000).toStringAsFixed(1)} kB'
      : '$n B';

  /// Inspect only locally produced ZIP metadata, never decompress file contents.
  static List<String> _largest(Uint8List bytes) {
    final dir = ZipDirectory()..read(InputMemoryStream(bytes));
    final entries =
        dir.fileHeaders
            .where((f) => !f.filename.endsWith('/') && f.compressedSize > 0)
            .toList()
          ..sort((a, b) => b.compressedSize.compareTo(a.compressedSize));
    return entries.take(3).map((f) {
      final name = f.filename
          .replaceAll('\\', '/')
          .replaceAll(RegExp(r'[\x00-\x1f\x7f]'), '?');
      final short = name.length <= 96
          ? name
          : '…${name.substring(name.length - 95)}';
      return '$short (${_size(f.compressedSize)})';
    }).toList();
  }

  /// Returns a completion callback. Failed, cancelled or skipped transfers must
  /// never replace the previous successful size. No filenames enter preferences.
  static Future<Future<void> Function()> prepare(
    WebDavConfig config,
    String path,
    Uint8List bytes,
  ) async {
    final scope = PackageSyncStateStore.scopeFor(config);
    final key =
        'hub_upload_bytes_v1_${sha256.convert(utf8.encode('$scope|$path'))}';
    final n = bytes.length;
    int? previous;
    try {
      previous = (await SharedPreferences.getInstance()).getInt(key);
    } catch (_) {
      // A missing preference store must not block the absolute check.
    }
    final large = n > limit;
    final growth = previous != null && previous > 0 && n > previous * 3;
    final owner = Zone.current[_zoneKey] as UploadSizeWarnings?;
    if (owner != null && (large || growth)) {
      final name = path.split('/').last;
      final reasons = [
        if (large) tr('超过 10 MB', 'over 10 MB'),
        if (growth) tr('超过上次的 3 倍', 'over 3× previous'),
      ].join(', ');
      final sizes = previous == null
          ? _size(n)
          : '${_size(previous)} → ${_size(n)}';
      final label = tr('上传体积预警', 'Upload size warning');
      var message = '⚠ $label · $name · $sizes ($reasons)';
      if (name.endsWith('.zip')) {
        try {
          final files = await Isolate.run(() => _largest(bytes));
          if (files.isNotEmpty) {
            message +=
                '\n${tr("压缩后占用最大", "Largest compressed entries")} · ${files.join(", ")}';
          }
        } catch (_) {
          // Diagnostics are best effort, the size warning still applies.
        }
      }
      owner._messages[key] = message;
    }
    return () async {
      if (n == previous) return;
      try {
        await (await SharedPreferences.getInstance()).setInt(key, n);
      } catch (_) {
        // Never turn a successful upload into a failure for local telemetry.
      }
    };
  }
}

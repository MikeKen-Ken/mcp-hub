import 'dart:convert';
import 'dart:typed_data';

/// Preserve device-owned fields only on a unique match. Never move a secret
/// to another hook by array position.
abstract final class PortableJson {
  static const local = {
    'env',
    'environment',
    'mcpservers',
    'mcp_servers',
    'webdav',
    'webdavconfig',
    'remotecontrolhostname',
  };
  static String? _id(dynamic item) {
    if (item is Map) {
      for (final key in ['id', 'command', 'name', 'matcher']) {
        if (item[key] is String && item[key] != '') return '$key:${item[key]}';
      }
    }
    return null;
  }

  static bool _private(dynamic value) {
    if (value is Map) {
      return value.entries.any(
        (e) =>
            local.contains(e.key.toString().toLowerCase()) || _private(e.value),
      );
    }
    return value is List && value.any(_private);
  }

  static void filter(dynamic incoming, [dynamic old]) {
    if (((incoming is Map && old is List) ||
            (incoming is List && old is Map)) &&
        _private(old)) {
      throw const FormatException('Cannot match local settings across types');
    }
    if (incoming is Map) {
      final existing = old is Map ? old : const <Object?, Object?>{};
      for (final key in {...incoming.keys, ...existing.keys}) {
        if (local.contains(key.toString().toLowerCase())) {
          incoming.remove(key);
          if (existing.containsKey(key)) incoming[key] = existing[key];
        } else if (!incoming.containsKey(key) && existing[key] is Map) {
          final keep = <String, dynamic>{};
          filter(keep, existing[key]);
          if (keep.isNotEmpty) incoming[key] = keep;
        } else {
          filter(incoming[key], existing[key]);
        }
      }
    } else if (incoming is List) {
      final before = old is List ? old : const <Object?>[];
      for (final item in incoming) {
        filter(item);
      }
      for (final item in before.where(_private)) {
        final id = _id(item);
        final matches = incoming.where((e) => _id(e) == id);
        if (id == null ||
            matches.length != 1 ||
            before.where((e) => _id(e) == id).length != 1) {
          throw const FormatException('Cannot safely match local hook');
        }
        filter(matches.single, item);
      }
    } else if (_private(old)) {
      throw const FormatException('Cannot safely replace local settings');
    }
  }

  static Uint8List hooks(Uint8List bytes, [Uint8List? existing]) {
    try {
      final content = jsonDecode(utf8.decode(bytes));
      final previous = existing == null
          ? null
          : jsonDecode(utf8.decode(existing));
      if (content is! Map) throw const FormatException();
      if (!_private(content) && !_private(previous)) return bytes;
      filter(content, previous);
      return utf8.encode(const JsonEncoder.withIndent('  ').convert(content));
    } on FormatException {
      throw const FormatException('Cannot safely migrate hooks.json');
    }
  }
}

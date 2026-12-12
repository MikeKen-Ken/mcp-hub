import 'dart:io';

/// Windows 瞬时文件锁重试、字节一致跳过及自底向上安全删除工具（纯 Dart，可用于后台 Isolate）。
abstract final class ResilientFileOps {
  static const List<int> defaultLockRetryDelaysMs = [80, 180, 350, 700, 1200];
  static const List<int> fastLockRetryDelaysMs = [80, 200];

  static bool isTransientLockError(FileSystemException e) {
    final code = e.osError?.errorCode;
    return code == 32 || code == 33 || code == 5 || code == 145;
  }

  static Future<T> withLockRetry<T>(
    Future<T> Function() action, {
    List<int> delaysMs = defaultLockRetryDelaysMs,
  }) async {
    var attempt = 0;
    while (true) {
      try {
        return await action();
      } on FileSystemException catch (e) {
        if (!isTransientLockError(e) || attempt >= delaysMs.length) {
          rethrow;
        }
        await Future<void>.delayed(Duration(milliseconds: delaysMs[attempt]));
        attempt += 1;
      }
    }
  }

  static T withLockRetrySync<T>(
    T Function() action, {
    List<int> delaysMs = defaultLockRetryDelaysMs,
  }) {
    var attempt = 0;
    while (true) {
      try {
        return action();
      } on FileSystemException catch (e) {
        if (!isTransientLockError(e) || attempt >= delaysMs.length) {
          rethrow;
        }
        sleep(Duration(milliseconds: delaysMs[attempt]));
        attempt += 1;
      }
    }
  }

  static Future<bool> filesEqual(File a, File b) async {
    try {
      final lenA = await a.length();
      final lenB = await b.length();
      if (lenA != lenB) return false;
      if (lenA == 0) return true;
      final bytesA = await a.readAsBytes();
      final bytesB = await b.readAsBytes();
      return _bytesEqual(bytesA, bytesB);
    } catch (_) {
      return false;
    }
  }

  static bool filesEqualSync(File a, File b) {
    try {
      final lenA = a.lengthSync();
      final lenB = b.lengthSync();
      if (lenA != lenB) return false;
      if (lenA == 0) return true;
      final bytesA = a.readAsBytesSync();
      final bytesB = b.readAsBytesSync();
      return _bytesEqual(bytesA, bytesB);
    } catch (_) {
      return false;
    }
  }

  static bool _bytesEqual(List<int> bytesA, List<int> bytesB) {
    if (bytesA.length != bytesB.length) return false;
    for (var i = 0; i < bytesA.length; i++) {
      if (bytesA[i] != bytesB[i]) return false;
    }
    return true;
  }

  /// 目标为普通文件且内容逐字节一致时跳过写入（返回 `false`）；否则带锁重试与冲突清理后覆盖（返回 `true`）。
  static Future<bool> copyFileIfChanged(
    File source,
    File dest, {
    List<int> delaysMs = defaultLockRetryDelaysMs,
  }) async {
    final destType = await FileSystemEntity.type(
      dest.path,
      followLinks: false,
    );
    if (destType == FileSystemEntityType.file && await filesEqual(source, dest)) {
      return false;
    }
    await dest.parent.create(recursive: true);
    await withLockRetry(() async {
      final curType = await FileSystemEntity.type(
        dest.path,
        followLinks: false,
      );
      if (curType == FileSystemEntityType.directory) {
        await deleteEntityResilient(
          Directory(dest.path),
          delaysMs: delaysMs,
        );
      } else if (curType == FileSystemEntityType.link) {
        await Link(dest.path).delete();
      }
      try {
        await source.copy(dest.path);
      } on FileSystemException catch (e) {
        if (isTransientLockError(e)) rethrow;
        await _clearConflictAsync(dest, delaysMs);
        await source.copy(dest.path);
      }
    }, delaysMs: delaysMs);
    return true;
  }

  /// [copyFileIfChanged] 的同步版本，供后台 Isolate 执行。
  static bool copyFileIfChangedSync(
    File source,
    File dest, {
    List<int> delaysMs = defaultLockRetryDelaysMs,
  }) {
    final destType = FileSystemEntity.typeSync(dest.path, followLinks: false);
    if (destType == FileSystemEntityType.file && filesEqualSync(source, dest)) {
      return false;
    }
    dest.parent.createSync(recursive: true);
    withLockRetrySync(() {
      final curType = FileSystemEntity.typeSync(dest.path, followLinks: false);
      if (curType == FileSystemEntityType.directory) {
        deleteEntityResilientSync(
          Directory(dest.path),
          delaysMs: delaysMs,
        );
      } else if (curType == FileSystemEntityType.link) {
        Link(dest.path).deleteSync();
      }
      try {
        source.copySync(dest.path);
      } on FileSystemException catch (e) {
        if (isTransientLockError(e)) rethrow;
        _clearConflictSync(dest, delaysMs);
        source.copySync(dest.path);
      }
    }, delaysMs: delaysMs);
    return true;
  }

  static Future<void> _clearConflictAsync(File dest, List<int> delaysMs) async {
    final conflictType = await FileSystemEntity.type(
      dest.path,
      followLinks: false,
    );
    if (conflictType == FileSystemEntityType.directory) {
      await deleteEntityResilient(Directory(dest.path), delaysMs: delaysMs);
    } else if (conflictType == FileSystemEntityType.link) {
      await Link(dest.path).delete();
    } else if (conflictType == FileSystemEntityType.file) {
      await dest.delete();
    } else {
      throw FileSystemException('Target copy conflict', dest.path);
    }
  }

  static void _clearConflictSync(File dest, List<int> delaysMs) {
    final conflictType = FileSystemEntity.typeSync(
      dest.path,
      followLinks: false,
    );
    if (conflictType == FileSystemEntityType.directory) {
      deleteEntityResilientSync(Directory(dest.path), delaysMs: delaysMs);
    } else if (conflictType == FileSystemEntityType.link) {
      Link(dest.path).deleteSync();
    } else if (conflictType == FileSystemEntityType.file) {
      dest.deleteSync();
    } else {
      throw FileSystemException('Target copy conflict', dest.path);
    }
  }

  /// 仅在目标文本变化时写入文件（返回 `true`），内容一致则跳过（返回 `false`）。
  static Future<bool> writeStringIfChanged(
    File file,
    String content, {
    List<int> delaysMs = defaultLockRetryDelaysMs,
  }) async {
    final type = await FileSystemEntity.type(file.path, followLinks: false);
    if (type == FileSystemEntityType.file) {
      try {
        if (await file.readAsString() == content) {
          return false;
        }
      } catch (_) {}
    }
    await file.parent.create(recursive: true);
    await withLockRetry(() async {
      final curType = await FileSystemEntity.type(
        file.path,
        followLinks: false,
      );
      if (curType == FileSystemEntityType.directory) {
        await deleteEntityResilient(Directory(file.path), delaysMs: delaysMs);
      } else if (curType == FileSystemEntityType.link) {
        await Link(file.path).delete();
      }
      await file.writeAsString(content);
    }, delaysMs: delaysMs);
    return true;
  }

  /// 删除文件或目录；遇到 Windows 瞬时共享锁时退避重试并回退自底向上逐项清理。
  static Future<void> deleteEntityResilient(
    FileSystemEntity entity, {
    List<int> delaysMs = defaultLockRetryDelaysMs,
  }) async {
    if (entity is! Directory) {
      await withLockRetry(() async {
        if (await entity.exists()) {
          await entity.delete();
        }
      }, delaysMs: delaysMs);
      return;
    }
    try {
      await withLockRetry(() async {
        if (await entity.exists()) {
          await entity.delete(recursive: true);
        }
      }, delaysMs: fastLockRetryDelaysMs);
    } on FileSystemException catch (e) {
      if (!isTransientLockError(e)) rethrow;
      if (!await entity.exists()) return;
      final children = await entity.list(followLinks: false).toList();
      for (final child in children) {
        if (child is Directory) continue;
        await deleteEntityResilient(child, delaysMs: delaysMs);
      }
      for (final child in children) {
        if (child is Directory) {
          await deleteEntityResilient(child, delaysMs: delaysMs);
        }
      }
      await withLockRetry(() async {
        if (await entity.exists()) {
          await entity.delete();
        }
      }, delaysMs: delaysMs);
    }
  }

  /// [deleteEntityResilient] 的同步版本，供后台 Isolate 执行。
  static void deleteEntityResilientSync(
    FileSystemEntity entity, {
    List<int> delaysMs = defaultLockRetryDelaysMs,
  }) {
    if (entity is! Directory) {
      withLockRetrySync(() {
        if (entity.existsSync()) {
          entity.deleteSync();
        }
      }, delaysMs: delaysMs);
      return;
    }
    try {
      withLockRetrySync(() {
        if (entity.existsSync()) {
          entity.deleteSync(recursive: true);
        }
      }, delaysMs: fastLockRetryDelaysMs);
    } on FileSystemException catch (e) {
      if (!isTransientLockError(e)) rethrow;
      if (!entity.existsSync()) return;
      final children = entity.listSync(followLinks: false);
      for (final child in children) {
        if (child is Directory) continue;
        deleteEntityResilientSync(child, delaysMs: delaysMs);
      }
      for (final child in children) {
        if (child is Directory) {
          deleteEntityResilientSync(child, delaysMs: delaysMs);
        }
      }
      withLockRetrySync(() {
        if (entity.existsSync()) {
          entity.deleteSync();
        }
      }, delaysMs: delaysMs);
    }
  }
}

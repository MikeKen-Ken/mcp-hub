import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

/// Windows 瞬时文件锁重试、字节一致跳过及自底向上安全删除工具（纯 Dart，可用于后台 Isolate）。
abstract final class ResilientFileOps {
  static const List<int> defaultLockRetryDelaysMs = [80, 180, 350, 700, 1200];
  static const List<int> fastLockRetryDelaysMs = [80, 200];
  static final Random _rand = Random();

  static String _uniqueSuffix() =>
      '${DateTime.now().microsecondsSinceEpoch}_${_rand.nextInt(1 << 30)}';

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

  static const int _chunkSize = 64 * 1024;

  static Future<bool> filesEqual(File a, File b) async {
    try {
      final lenA = await a.length();
      final lenB = await b.length();
      if (lenA != lenB) return false;
      if (lenA == 0) return true;
      if (lenA <= _chunkSize) {
        final bytesA = await a.readAsBytes();
        final bytesB = await b.readAsBytes();
        return _bytesEqual(bytesA, bytesB);
      }
      RandomAccessFile? rafA;
      RandomAccessFile? rafB;
      try {
        rafA = await a.open();
        rafB = await b.open();
        final bufA = Uint8List(_chunkSize);
        final bufB = Uint8List(_chunkSize);
        var remaining = lenA;
        while (remaining > 0) {
          final want = remaining < _chunkSize ? remaining : _chunkSize;
          final readA = await _readExact(rafA, bufA, want);
          final readB = await _readExact(rafB, bufB, want);
          if (readA != readB || readA != want) return false;
          for (var i = 0; i < readA; i++) {
            if (bufA[i] != bufB[i]) return false;
          }
          remaining -= readA;
        }
        return true;
      } finally {
        try {
          await rafA?.close();
        } catch (_) {}
        try {
          await rafB?.close();
        } catch (_) {}
      }
    } catch (_) {
      return false;
    }
  }

  static Future<int> _readExact(
    RandomAccessFile raf,
    Uint8List buf,
    int count,
  ) async {
    var total = 0;
    while (total < count) {
      final n = await raf.readInto(buf, total, count);
      if (n <= 0) break;
      total += n;
    }
    return total;
  }

  static int _readExactSync(RandomAccessFile raf, Uint8List buf, int count) {
    var total = 0;
    while (total < count) {
      final n = raf.readIntoSync(buf, total, count);
      if (n <= 0) break;
      total += n;
    }
    return total;
  }

  static bool filesEqualSync(File a, File b) {
    try {
      final lenA = a.lengthSync();
      final lenB = b.lengthSync();
      if (lenA != lenB) return false;
      if (lenA == 0) return true;
      if (lenA <= _chunkSize) {
        final bytesA = a.readAsBytesSync();
        final bytesB = b.readAsBytesSync();
        return _bytesEqual(bytesA, bytesB);
      }
      RandomAccessFile? rafA;
      RandomAccessFile? rafB;
      try {
        rafA = a.openSync();
        rafB = b.openSync();
        final bufA = Uint8List(_chunkSize);
        final bufB = Uint8List(_chunkSize);
        var remaining = lenA;
        while (remaining > 0) {
          final want = remaining < _chunkSize ? remaining : _chunkSize;
          final readA = _readExactSync(rafA, bufA, want);
          final readB = _readExactSync(rafB, bufB, want);
          if (readA != readB || readA != want) return false;
          for (var i = 0; i < readA; i++) {
            if (bufA[i] != bufB[i]) return false;
          }
          remaining -= readA;
        }
        return true;
      } finally {
        try {
          rafA?.closeSync();
        } catch (_) {}
        try {
          rafB?.closeSync();
        } catch (_) {}
      }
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

  /// 同目录临时文件复制并带锁重试原子替换目标（带冲突清理与 `.old` 回滚保护）。
  static Future<void> copyFileAtomic(
    File source,
    File dest, {
    List<int> delaysMs = defaultLockRetryDelaysMs,
  }) async {
    await dest.parent.create(recursive: true);
    final tmp = File('${dest.path}.${_uniqueSuffix()}.tmp');
    try {
      await source.copy(tmp.path);
      await _replaceAtomicWithRetry(
        tmp: tmp,
        file: dest,
        keepBackup: false,
        delaysMs: delaysMs,
      );
    } catch (_) {
      try {
        if (await tmp.exists()) await tmp.delete();
      } catch (_) {}
      rethrow;
    }
  }

  /// 同目录临时文件写入并 `flush: true`，带锁重试原子替换目标（可选保留 `.bak`）。
  static Future<void> writeBytesAtomic(
    File file,
    List<int> bytes, {
    bool keepBackup = false,
    List<int> delaysMs = defaultLockRetryDelaysMs,
  }) async {
    await file.parent.create(recursive: true);
    final tmp = File('${file.path}.${_uniqueSuffix()}.tmp');
    try {
      await tmp.writeAsBytes(bytes, flush: true);
      await _replaceAtomicWithRetry(
        tmp: tmp,
        file: file,
        keepBackup: keepBackup,
        delaysMs: delaysMs,
      );
    } catch (_) {
      try {
        if (await tmp.exists()) await tmp.delete();
      } catch (_) {}
      rethrow;
    }
  }

  static Future<void> _replaceAtomicWithRetry({
    required File tmp,
    required File file,
    required bool keepBackup,
    required List<int> delaysMs,
  }) {
    return withLockRetry(() async {
      final curType = await FileSystemEntity.type(
        file.path,
        followLinks: false,
      );
      if (curType == FileSystemEntityType.directory) {
        await deleteEntityResilient(Directory(file.path), delaysMs: delaysMs);
      } else if (curType == FileSystemEntityType.link) {
        await Link(file.path).delete();
      } else if (keepBackup && curType == FileSystemEntityType.file) {
        try {
          await file.copy('${file.path}.bak');
        } catch (_) {}
      }
      try {
        await tmp.rename(file.path);
      } on FileSystemException {
        final afterType = await FileSystemEntity.type(
          file.path,
          followLinks: false,
        );
        if (afterType != FileSystemEntityType.file) rethrow;
        final old = File('${file.path}.${_uniqueSuffix()}.old');
        await file.rename(old.path);
        try {
          await tmp.rename(file.path);
        } catch (_) {
          try {
            await old.rename(file.path);
          } catch (_) {}
          rethrow;
        }
        try {
          await old.delete();
        } catch (_) {}
      }
    }, delaysMs: delaysMs);
  }

  /// [writeBytesAtomic] 的 UTF-8 文本快捷版本。
  static Future<void> writeStringAtomic(
    File file,
    String content, {
    bool keepBackup = false,
    List<int> delaysMs = defaultLockRetryDelaysMs,
  }) {
    return writeBytesAtomic(
      file,
      utf8.encode(content),
      keepBackup: keepBackup,
      delaysMs: delaysMs,
    );
  }

  /// 确保 [targetPath] 位于 [rootDir] 内且沿线不存在 Symlink / Junction。
  static Future<void> assertNoSymlinkBetween({
    required String rootDir,
    required String targetPath,
  }) async {
    final normRoot = p.normalize(p.absolute(rootDir));
    final normTarget = p.normalize(p.absolute(targetPath));
    if (!p.equals(normTarget, normRoot) && !p.isWithin(normRoot, normTarget)) {
      throw FormatException('Invalid destination outside root: $targetPath');
    }
    for (var check = normTarget; ; check = p.dirname(check)) {
      if (await FileSystemEntity.isLink(check)) {
        throw FormatException('Linked destination: $check');
      }
      if (p.equals(check, normRoot) || check == p.dirname(check)) break;
    }
  }

  /// [assertNoSymlinkBetween] 的同步版本，供后台 Isolate 执行。
  static void assertNoSymlinkBetweenSync({
    required String rootDir,
    required String targetPath,
  }) {
    final normRoot = p.normalize(p.absolute(rootDir));
    final normTarget = p.normalize(p.absolute(targetPath));
    if (!p.equals(normTarget, normRoot) && !p.isWithin(normRoot, normTarget)) {
      throw FormatException('Invalid destination outside root: $targetPath');
    }
    for (var check = normTarget; ; check = p.dirname(check)) {
      if (FileSystemEntity.isLinkSync(check)) {
        throw FormatException('Linked destination: $check');
      }
      if (p.equals(check, normRoot) || check == p.dirname(check)) break;
    }
  }

  /// 仅在目标文本变化时写入文件（返回 `true`），内容一致则跳过（返回 `false`）。
  static Future<bool> writeStringIfChanged(
    File file,
    String content, {
    bool keepBackup = false,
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
    await writeStringAtomic(
      file,
      content,
      keepBackup: keepBackup,
      delaysMs: delaysMs,
    );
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

  /// 保留 [dir] 下匹配 [prefix]（及可选 [matcher]）的最近 [keep] 个备份子目录（按修改时间及名称倒序）。
  /// [preservePath] 指定的当次新建目录始终保留，避免同时间戳下被误删。
  static Future<void> pruneOldBackupDirs(
    Directory dir,
    String prefix,
    int keep, {
    String? preservePath,
    bool Function(String baseName)? matcher,
  }) async {
    try {
      if (!await dir.exists()) return;
      final normalizedPreserve = preservePath == null
          ? null
          : p.normalize(p.absolute(preservePath));
      final items = <(Directory, DateTime)>[];
      await for (final entity in dir.list(followLinks: false)) {
        if (entity is! Directory) continue;
        final baseName = p.basename(entity.path);
        if (!baseName.startsWith(prefix)) continue;
        if (matcher != null && !matcher(baseName)) continue;
        if (normalizedPreserve != null &&
            p.equals(p.normalize(p.absolute(entity.path)), normalizedPreserve)) {
          continue;
        }
        try {
          items.add((entity, (await entity.stat()).modified));
        } catch (_) {}
      }
      final maxOthers = normalizedPreserve == null ? keep : keep - 1;
      final retainCount = maxOthers < 0 ? 0 : maxOthers;
      if (items.length <= retainCount) return;
      items.sort((a, b) {
        final cmp = b.$2.compareTo(a.$2);
        if (cmp != 0) return cmp;
        return p.basename(b.$1.path).compareTo(p.basename(a.$1.path));
      });
      for (final old in items.skip(retainCount)) {
        try {
          await deleteEntityResilient(old.$1);
        } catch (_) {}
      }
    } catch (_) {}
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

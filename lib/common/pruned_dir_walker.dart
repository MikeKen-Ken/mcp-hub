import 'dart:ffi' as ffi;
import 'dart:io';
import 'dart:isolate';

import 'package:path/path.dart' as p;

import 'resilient_file_ops.dart';
import 'sync_pack_filter.dart';

typedef PrunedFileEntry = ({
  String filePath,
  String relativePosix,
  List<String> segments,
});

typedef PrunedExclusionPredicate =
    bool Function(List<String> relativeSegments, {required bool isDirectory});

/// Non-recursive pruned directory traversal helpers (safe for background
/// `Isolate.run` execution) that check directory exclusions *before* descending
/// into heavy trees like `node_modules` or `.git`.
abstract final class PrunedDirWalker {
  static Future<List<PrunedFileEntry>> collectFiles({
    required String rootDir,
    bool skipDotEntries = false,
    bool useSyncPackFilter = false,
    bool useSyncIgnore = false,
    PrunedExclusionPredicate? isExcluded,
    bool sortByRelativePath = false,
  }) => Isolate.run(
    () => collectFilesSync(
      rootDir: rootDir,
      skipDotEntries: skipDotEntries,
      useSyncPackFilter: useSyncPackFilter,
      useSyncIgnore: useSyncIgnore,
      isExcluded: isExcluded,
      sortByRelativePath: sortByRelativePath,
    ),
  );

  static List<PrunedFileEntry> collectFilesSync({
    required String rootDir,
    bool skipDotEntries = false,
    bool useSyncPackFilter = false,
    bool useSyncIgnore = false,
    PrunedExclusionPredicate? isExcluded,
    bool sortByRelativePath = false,
  }) {
    final root = Directory(rootDir);
    if (!root.existsSync()) return const [];

    final rootScope = useSyncIgnore
        ? const SyncIgnoreScope.empty().enterDirectorySync(root, '')
        : const SyncIgnoreScope.empty();
    final entries = <PrunedFileEntry>[];
    final stack = <({
      Directory dir,
      List<String> relParts,
      String relPosix,
      SyncIgnoreScope scope,
    })>[
      (dir: root, relParts: const [], relPosix: '', scope: rootScope),
    ];

    while (stack.isNotEmpty) {
      final frame = stack.removeLast();
      final List<FileSystemEntity> children;
      try {
        children = frame.dir.listSync(followLinks: false);
      } catch (_) {
        continue;
      }

      for (final entity in children) {
        if (entity is Link) continue;
        final name = p.basename(entity.path);
        final nextParts = [...frame.relParts, name];
        final relPosix = frame.relPosix.isEmpty
            ? name
            : '${frame.relPosix}/$name';

        if (entity is Directory) {
          if (skipDotEntries && name.startsWith('.')) continue;
          if (useSyncPackFilter && SyncPackFilter.shouldSkipSegment(name)) {
            continue;
          }
          if (isExcluded != null && isExcluded(nextParts, isDirectory: true)) {
            continue;
          }
          if (useSyncIgnore &&
              frame.scope.matches(relPosix, isDirectory: true)) {
            continue;
          }
          final childScope = useSyncIgnore
              ? frame.scope.enterDirectorySync(entity, relPosix)
              : frame.scope;
          stack.add((
            dir: entity,
            relParts: nextParts,
            relPosix: relPosix,
            scope: childScope,
          ));
        } else if (entity is File) {
          final allowSyncIgnore =
              (useSyncPackFilter || useSyncIgnore) &&
              SyncPackFilter.isAllowedDotEntry(name);
          if (skipDotEntries && name.startsWith('.') && !allowSyncIgnore) {
            continue;
          }
          if (!allowSyncIgnore) {
            if (useSyncPackFilter && SyncPackFilter.shouldSkipFileName(name)) {
              continue;
            }
            if (isExcluded != null &&
                isExcluded(nextParts, isDirectory: false)) {
              continue;
            }
            if (useSyncIgnore &&
                frame.scope.matches(relPosix, isDirectory: false)) {
              continue;
            }
          }
          entries.add((
            filePath: entity.path,
            relativePosix: relPosix,
            segments: nextParts,
          ));
        }
      }
    }

    if (sortByRelativePath) {
      entries.sort((a, b) => a.relativePosix.compareTo(b.relativePosix));
    }
    return entries;
  }

  static Future<bool> hasAnyIncludedFile({
    required String dirPath,
    bool skipDotEntries = false,
    bool useSyncPackFilter = false,
    bool useSyncIgnore = false,
    PrunedExclusionPredicate? isExcluded,
  }) => Isolate.run(
    () => hasAnyIncludedFileSync(
      dirPath: dirPath,
      skipDotEntries: skipDotEntries,
      useSyncPackFilter: useSyncPackFilter,
      useSyncIgnore: useSyncIgnore,
      isExcluded: isExcluded,
    ),
  );

  static bool hasAnyIncludedFileSync({
    required String dirPath,
    bool skipDotEntries = false,
    bool useSyncPackFilter = false,
    bool useSyncIgnore = false,
    PrunedExclusionPredicate? isExcluded,
  }) {
    final root = Directory(dirPath);
    if (!root.existsSync()) return false;

    final rootScope = useSyncIgnore
        ? const SyncIgnoreScope.empty().enterDirectorySync(root, '')
        : const SyncIgnoreScope.empty();
    final stack = <({
      Directory dir,
      List<String> relParts,
      String relPosix,
      SyncIgnoreScope scope,
    })>[
      (dir: root, relParts: const [], relPosix: '', scope: rootScope),
    ];

    while (stack.isNotEmpty) {
      final frame = stack.removeLast();
      final List<FileSystemEntity> children;
      try {
        children = frame.dir.listSync(followLinks: false);
      } catch (_) {
        continue;
      }

      for (final entity in children) {
        if (entity is Link) continue;
        final name = p.basename(entity.path);
        final nextParts = [...frame.relParts, name];
        final relPosix = frame.relPosix.isEmpty
            ? name
            : '${frame.relPosix}/$name';

        if (entity is Directory) {
          if (skipDotEntries && name.startsWith('.')) continue;
          if (useSyncPackFilter && SyncPackFilter.shouldSkipSegment(name)) {
            continue;
          }
          if (isExcluded != null && isExcluded(nextParts, isDirectory: true)) {
            continue;
          }
          if (useSyncIgnore &&
              frame.scope.matches(relPosix, isDirectory: true)) {
            continue;
          }
          final childScope = useSyncIgnore
              ? frame.scope.enterDirectorySync(entity, relPosix)
              : frame.scope;
          stack.add((
            dir: entity,
            relParts: nextParts,
            relPosix: relPosix,
            scope: childScope,
          ));
        } else if (entity is File) {
          final allowSyncIgnore =
              (useSyncPackFilter || useSyncIgnore) &&
              SyncPackFilter.isAllowedDotEntry(name);
          if (skipDotEntries && name.startsWith('.') && !allowSyncIgnore) {
            continue;
          }
          if (!allowSyncIgnore) {
            if (useSyncPackFilter && SyncPackFilter.shouldSkipFileName(name)) {
              continue;
            }
            if (isExcluded != null &&
                isExcluded(nextParts, isDirectory: false)) {
              continue;
            }
            if (useSyncIgnore &&
                frame.scope.matches(relPosix, isDirectory: false)) {
              continue;
            }
          }
          return true;
        }
      }
    }
    return false;
  }

  static Future<int> copyFilteredDirectory({
    required String sourceDir,
    required String targetDir,
    bool skipDotEntries = false,
    bool useSyncPackFilter = true,
    bool useSyncIgnore = true,
    PrunedExclusionPredicate? isExcluded,
  }) => Isolate.run(
    () => copyFilteredDirectorySync(
      sourceDir: sourceDir,
      targetDir: targetDir,
      skipDotEntries: skipDotEntries,
      useSyncPackFilter: useSyncPackFilter,
      useSyncIgnore: useSyncIgnore,
      isExcluded: isExcluded,
    ),
  );

  static int copyFilteredDirectorySync({
    required String sourceDir,
    required String targetDir,
    bool skipDotEntries = false,
    bool useSyncPackFilter = true,
    bool useSyncIgnore = true,
    PrunedExclusionPredicate? isExcluded,
  }) {
    final src = Directory(sourceDir);
    if (!src.existsSync()) return 0;

    if (FileSystemEntity.isLinkSync(targetDir)) {
      throw FormatException('Linked destination: $targetDir');
    }
    final dstType = FileSystemEntity.typeSync(targetDir, followLinks: false);
    if (dstType == FileSystemEntityType.file) {
      ResilientFileOps.deleteEntityResilientSync(File(targetDir));
    }
    Directory(targetDir).createSync(recursive: true);

    final rootScope = useSyncIgnore
        ? const SyncIgnoreScope.empty().enterDirectorySync(src, '')
        : const SyncIgnoreScope.empty();
    final stack = <({
      Directory srcDir,
      String dstPath,
      List<String> relParts,
      String relPosix,
      SyncIgnoreScope scope,
    })>[
      (
        srcDir: src,
        dstPath: targetDir,
        relParts: const [],
        relPosix: '',
        scope: rootScope,
      ),
    ];

    var files = 0;
    while (stack.isNotEmpty) {
      final frame = stack.removeLast();
      final List<FileSystemEntity> children;
      try {
        children = frame.srcDir.listSync(followLinks: false);
      } catch (_) {
        continue;
      }

      for (final entity in children) {
        if (entity is Link) continue;
        final name = p.basename(entity.path);
        final nextParts = [...frame.relParts, name];
        final relPosix = frame.relPosix.isEmpty
            ? name
            : '${frame.relPosix}/$name';

        if (entity is Directory) {
          if (skipDotEntries && name.startsWith('.')) continue;
          if (useSyncPackFilter && SyncPackFilter.shouldSkipSegment(name)) {
            continue;
          }
          if (isExcluded != null && isExcluded(nextParts, isDirectory: true)) {
            continue;
          }
          if (useSyncIgnore &&
              frame.scope.matches(relPosix, isDirectory: true)) {
            continue;
          }
          final childDstPath = p.join(frame.dstPath, name);
          ResilientFileOps.assertNoSymlinkBetweenSync(
            rootDir: targetDir,
            targetPath: childDstPath,
          );
          final childType = FileSystemEntity.typeSync(
            childDstPath,
            followLinks: false,
          );
          if (childType == FileSystemEntityType.file) {
            ResilientFileOps.deleteEntityResilientSync(File(childDstPath));
          }
          Directory(childDstPath).createSync(recursive: true);
          final childScope = useSyncIgnore
              ? frame.scope.enterDirectorySync(entity, relPosix)
              : frame.scope;
          stack.add((
            srcDir: entity,
            dstPath: childDstPath,
            relParts: nextParts,
            relPosix: relPosix,
            scope: childScope,
          ));
        } else if (entity is File) {
          final allowSyncIgnore =
              (useSyncPackFilter || useSyncIgnore) &&
              SyncPackFilter.isAllowedDotEntry(name);
          if (skipDotEntries && name.startsWith('.') && !allowSyncIgnore) {
            continue;
          }
          if (!allowSyncIgnore) {
            if (useSyncPackFilter && SyncPackFilter.shouldSkipFileName(name)) {
              continue;
            }
            if (isExcluded != null &&
                isExcluded(nextParts, isDirectory: false)) {
              continue;
            }
            if (useSyncIgnore &&
                frame.scope.matches(relPosix, isDirectory: false)) {
              continue;
            }
          }
          final destFile = File(p.join(frame.dstPath, name));
          ResilientFileOps.assertNoSymlinkBetweenSync(
            rootDir: targetDir,
            targetPath: destFile.path,
          );
          ResilientFileOps.copyFileIfChangedSync(entity, destFile);
          files += 1;
        }
      }
    }
    return files;
  }

  static bool directoryContainsBinarySync({
    required String dirPath,
    required Set<String> binarySuffixes,
    bool skipDotEntries = false,
    bool useSyncPackFilter = true,
  }) {
    final root = Directory(dirPath);
    if (!root.existsSync()) return false;
    final stack = <Directory>[root];
    while (stack.isNotEmpty) {
      final dir = stack.removeLast();
      final List<FileSystemEntity> children;
      try {
        children = dir.listSync(followLinks: false);
      } catch (_) {
        return true;
      }
      for (final entity in children) {
        if (entity is Link) continue;
        final name = p.basename(entity.path);
        if (entity is Directory) {
          if (skipDotEntries && name.startsWith('.')) continue;
          if (useSyncPackFilter && SyncPackFilter.shouldSkipSegment(name)) {
            continue;
          }
          stack.add(entity);
        } else if (entity is File) {
          final lower = name.toLowerCase();
          for (final suffix in binarySuffixes) {
            if (lower.endsWith(suffix)) return true;
          }
        }
      }
    }
    return false;
  }

  /// Fast batch file stat (`size`, `mtimeMs`) inside background isolates.
  ///
  /// On Windows, groups paths by parent directory and uses `FindFirstFileW` /
  /// `FindNextFileW` to fetch metadata in one kernel directory enumeration per
  /// folder instead of opening thousands of individual file handles.
  static Map<String, ({int size, int mtimeMs})?> statFilesBatchSync(
    List<String> paths,
  ) {
    if (paths.isEmpty) return const {};
    if (Platform.isWindows) {
      return _WindowsBatchStat.statFiles(paths);
    }
    final out = <String, ({int size, int mtimeMs})?>{};
    for (final path in paths) {
      out[path] = _dartStatSync(path);
    }
    return out;
  }
}

({int size, int mtimeMs})? _dartStatSync(String path) {
  try {
    final stat = File(path).statSync();
    if (stat.type != FileSystemEntityType.file) return null;
    return (
      size: stat.size,
      mtimeMs: stat.modified.millisecondsSinceEpoch,
    );
  } catch (_) {
    return null;
  }
}

final class _Win32FileTime extends ffi.Struct {
  @ffi.Uint32()
  external int dwLowDateTime;

  @ffi.Uint32()
  external int dwHighDateTime;
}

final class _Win32FindDataW extends ffi.Struct {
  @ffi.Uint32()
  external int dwFileAttributes;

  external _Win32FileTime ftCreationTime;
  external _Win32FileTime ftLastAccessTime;
  external _Win32FileTime ftLastWriteTime;

  @ffi.Uint32()
  external int nFileSizeHigh;

  @ffi.Uint32()
  external int nFileSizeLow;

  @ffi.Uint32()
  external int dwReserved0;

  @ffi.Uint32()
  external int dwReserved1;

  @ffi.Array(260)
  external ffi.Array<ffi.Uint16> cFileName;

  @ffi.Array(14)
  external ffi.Array<ffi.Uint16> cAlternateFileName;
}

typedef _FindFirstFileWNative =
    ffi.IntPtr Function(
      ffi.Pointer<ffi.Uint16> lpFileName,
      ffi.Pointer<_Win32FindDataW> lpFindFileData,
    );
typedef _FindFirstFileWDart =
    int Function(
      ffi.Pointer<ffi.Uint16> lpFileName,
      ffi.Pointer<_Win32FindDataW> lpFindFileData,
    );
typedef _FindNextFileWNative =
    ffi.Int32 Function(
      ffi.IntPtr hFindFile,
      ffi.Pointer<_Win32FindDataW> lpFindFileData,
    );
typedef _FindNextFileWDart =
    int Function(int hFindFile, ffi.Pointer<_Win32FindDataW> lpFindFileData);
typedef _FindCloseNative = ffi.Int32 Function(ffi.IntPtr hFindFile);
typedef _FindCloseDart = int Function(int hFindFile);
typedef _GetProcessHeapNative = ffi.Pointer<ffi.Void> Function();
typedef _GetProcessHeapDart = ffi.Pointer<ffi.Void> Function();
typedef _HeapAllocNative =
    ffi.Pointer<ffi.Void> Function(ffi.Pointer<ffi.Void>, ffi.Uint32, ffi.IntPtr);
typedef _HeapAllocDart =
    ffi.Pointer<ffi.Void> Function(ffi.Pointer<ffi.Void>, int, int);
typedef _HeapFreeNative =
    ffi.Int32 Function(
      ffi.Pointer<ffi.Void>,
      ffi.Uint32,
      ffi.Pointer<ffi.Void>,
    );
typedef _HeapFreeDart =
    int Function(ffi.Pointer<ffi.Void>, int, ffi.Pointer<ffi.Void>);

abstract final class _WindowsBatchStat {
  static const int _fileAttributeDirectory = 0x10;
  static const int _fileAttributeReparsePoint = 0x400;
  static const int _invalidHandleValue = -1;
  static const int _windowsToUnixEpochMs = 11644473600000;

  static final ffi.DynamicLibrary _kernel32 = ffi.DynamicLibrary.open(
    'kernel32.dll',
  );
  static final _FindFirstFileWDart _findFirstFileW = _kernel32
      .lookupFunction<_FindFirstFileWNative, _FindFirstFileWDart>(
        'FindFirstFileW',
      );
  static final _FindNextFileWDart _findNextFileW = _kernel32
      .lookupFunction<_FindNextFileWNative, _FindNextFileWDart>(
        'FindNextFileW',
      );
  static final _FindCloseDart _findClose = _kernel32
      .lookupFunction<_FindCloseNative, _FindCloseDart>('FindClose');
  static final _GetProcessHeapDart _getProcessHeap = _kernel32
      .lookupFunction<_GetProcessHeapNative, _GetProcessHeapDart>(
        'GetProcessHeap',
      );
  static final _HeapAllocDart _heapAlloc = _kernel32
      .lookupFunction<_HeapAllocNative, _HeapAllocDart>('HeapAlloc');
  static final _HeapFreeDart _heapFree = _kernel32
      .lookupFunction<_HeapFreeNative, _HeapFreeDart>('HeapFree');

  static Map<String, ({int size, int mtimeMs})?> statFiles(List<String> paths) {
    final out = <String, ({int size, int mtimeMs})?>{};
    final byDir = <String, List<({String fullPath, String lowerName})>>{};

    for (final path in paths) {
      if (path.length >= 245) {
        out[path] = _dartStatSync(path);
        continue;
      }
      final dir = p.dirname(path);
      final name = p.basename(path);
      if (dir == path || name.isEmpty) {
        out[path] = _dartStatSync(path);
        continue;
      }
      (byDir[dir] ??= []).add((fullPath: path, lowerName: name.toLowerCase()));
    }

    if (byDir.isEmpty) return out;

    final heap = _getProcessHeap();
    final findData = _heapAlloc(
      heap,
      0,
      ffi.sizeOf<_Win32FindDataW>(),
    ).cast<_Win32FindDataW>();
    final patternBuf = _heapAlloc(heap, 0, 520 * 2).cast<ffi.Uint16>();
    try {
      for (final group in byDir.entries) {
        final dirPath = group.key;
        final items = group.value;
        if (items.length < 2) {
          final single = items.first;
          out[single.fullPath] = _statSingle(
            single.fullPath,
            findData,
            patternBuf,
          );
          continue;
        }
        final pattern = dirPath.endsWith(r'\') || dirPath.endsWith('/')
            ? '$dirPath*'
            : '$dirPath\\*';
        if (pattern.length >= 512) {
          for (final item in items) {
            out[item.fullPath] = _dartStatSync(item.fullPath);
          }
          continue;
        }
        final dirEntries = _scanDir(pattern, findData, patternBuf);
        if (dirEntries == null) {
          for (final item in items) {
            out[item.fullPath] = _dartStatSync(item.fullPath);
          }
          continue;
        }
        for (final item in items) {
          final entry = dirEntries[item.lowerName];
          if (entry == null) {
            out[item.fullPath] = null;
          } else if (entry.reparse) {
            out[item.fullPath] = _dartStatSync(item.fullPath);
          } else {
            out[item.fullPath] = (size: entry.size, mtimeMs: entry.mtimeMs);
          }
        }
      }
    } finally {
      _heapFree(heap, 0, patternBuf.cast());
      _heapFree(heap, 0, findData.cast());
    }
    return out;
  }

  static ({int size, int mtimeMs})? _statSingle(
    String path,
    ffi.Pointer<_Win32FindDataW> findData,
    ffi.Pointer<ffi.Uint16> buf,
  ) {
    final units = path.codeUnits;
    if (units.length >= 512) return _dartStatSync(path);
    for (var i = 0; i < units.length; i++) {
      buf[i] = units[i];
    }
    buf[units.length] = 0;
    final handle = _findFirstFileW(buf, findData);
    if (handle == _invalidHandleValue) return null;
    try {
      final attrs = findData.ref.dwFileAttributes;
      if ((attrs & _fileAttributeReparsePoint) != 0) {
        return _dartStatSync(path);
      }
      if ((attrs & _fileAttributeDirectory) != 0) {
        return null;
      }
      return (size: _readSize(findData.ref), mtimeMs: _readMtimeMs(findData.ref));
    } finally {
      _findClose(handle);
    }
  }

  static Map<String, ({int size, int mtimeMs, bool reparse})>? _scanDir(
    String pattern,
    ffi.Pointer<_Win32FindDataW> findData,
    ffi.Pointer<ffi.Uint16> buf,
  ) {
    final units = pattern.codeUnits;
    for (var i = 0; i < units.length; i++) {
      buf[i] = units[i];
    }
    buf[units.length] = 0;
    final handle = _findFirstFileW(buf, findData);
    if (handle == _invalidHandleValue) return null;
    final map = <String, ({int size, int mtimeMs, bool reparse})>{};
    try {
      do {
        final name = _readFileName(findData.ref.cFileName);
        if (name == '.' || name == '..') continue;
        final attrs = findData.ref.dwFileAttributes;
        final isReparse = (attrs & _fileAttributeReparsePoint) != 0;
        if (!isReparse && (attrs & _fileAttributeDirectory) != 0) continue;
        map[name.toLowerCase()] = (
          size: _readSize(findData.ref),
          mtimeMs: _readMtimeMs(findData.ref),
          reparse: isReparse,
        );
      } while (_findNextFileW(handle, findData) != 0);
    } finally {
      _findClose(handle);
    }
    return map;
  }

  static int _readSize(_Win32FindDataW ref) =>
      (ref.nFileSizeHigh << 32) | ref.nFileSizeLow;

  static int _readMtimeMs(_Win32FindDataW ref) {
    final ft =
        (ref.ftLastWriteTime.dwHighDateTime << 32) |
        ref.ftLastWriteTime.dwLowDateTime;
    return (ft ~/ 10000) - _windowsToUnixEpochMs;
  }

  static String _readFileName(ffi.Array<ffi.Uint16> arr) {
    final units = <int>[];
    for (var i = 0; i < 260; i++) {
      final c = arr[i];
      if (c == 0) break;
      units.add(c);
    }
    return String.fromCharCodes(units);
  }
}

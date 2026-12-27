import 'dart:ffi';
import 'dart:io';

import 'package:flutter/foundation.dart' show visibleForTesting;

final class _JobObjectBasicLimitInformation extends Struct {
  @Int64()
  external int perProcessUserTimeLimit;

  @Int64()
  external int perJobUserTimeLimit;

  @Uint32()
  external int limitFlags;

  @Size()
  external int minimumWorkingSetSize;

  @Size()
  external int maximumWorkingSetSize;

  @Uint32()
  external int activeProcessLimit;

  @Size()
  external int affinity;

  @Uint32()
  external int priorityClass;

  @Uint32()
  external int schedulingClass;
}

final class _IoCounters extends Struct {
  @Uint64()
  external int readOperationCount;

  @Uint64()
  external int writeOperationCount;

  @Uint64()
  external int otherOperationCount;

  @Uint64()
  external int readTransferCount;

  @Uint64()
  external int writeTransferCount;

  @Uint64()
  external int otherTransferCount;
}

final class _JobObjectExtendedLimitInformation extends Struct {
  external _JobObjectBasicLimitInformation basicLimitInformation;
  external _IoCounters ioInfo;

  @Size()
  external int processMemoryLimit;

  @Size()
  external int jobMemoryLimit;

  @Size()
  external int peakProcessMemoryUsed;

  @Size()
  external int peakJobMemoryUsed;
}

typedef _CreateJobObjectWNative =
    IntPtr Function(Pointer<Void> lpJobAttributes, Pointer<Void> lpName);
typedef _CreateJobObjectWDart =
    int Function(Pointer<Void> lpJobAttributes, Pointer<Void> lpName);

typedef _SetInformationJobObjectNative =
    Int32 Function(
      IntPtr hJob,
      Int32 jobObjectInfoClass,
      Pointer<Void> lpJobObjectInfo,
      Uint32 cbJobObjectInfoLength,
    );
typedef _SetInformationJobObjectDart =
    int Function(
      int hJob,
      int jobObjectInfoClass,
      Pointer<Void> lpJobObjectInfo,
      int cbJobObjectInfoLength,
    );

typedef _OpenProcessNative =
    IntPtr Function(
      Uint32 dwDesiredAccess,
      Int32 bInheritHandle,
      Uint32 dwProcessId,
    );
typedef _OpenProcessDart =
    int Function(int dwDesiredAccess, int bInheritHandle, int dwProcessId);

typedef _AssignProcessToJobObjectNative =
    Int32 Function(IntPtr hJob, IntPtr hProcess);
typedef _AssignProcessToJobObjectDart = int Function(int hJob, int hProcess);

typedef _CloseHandleNative = Int32 Function(IntPtr hObject);
typedef _CloseHandleDart = int Function(int hObject);

typedef _GetProcessHeapNative = IntPtr Function();
typedef _GetProcessHeapDart = int Function();

typedef _HeapAllocNative =
    Pointer<Void> Function(IntPtr hHeap, Uint32 dwFlags, Size dwBytes);
typedef _HeapAllocDart = Pointer<Void> Function(
  int hHeap,
  int dwFlags,
  int dwBytes,
);

typedef _HeapFreeNative =
    Int32 Function(IntPtr hHeap, Uint32 dwFlags, Pointer<Void> lpMem);
typedef _HeapFreeDart = int Function(int hHeap, int dwFlags, Pointer<Void> lpMem);

/// Pure `dart:ffi` wrapper around a Windows Job Object configured with
/// `JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE`.
///
/// Assigning spawned child processes ensures the OS terminates any orphaned
/// descendant tree if the Hub process exits unexpectedly or crashes.
/// On non-Windows platforms this is a safe no-op.
class WindowsJobObject {
  WindowsJobObject._(this._kernel32, this._jobHandle);

  WindowsJobObject._noop() : _kernel32 = null, _jobHandle = 0;

  static const int _jobObjectExtendedLimitInformationClass = 9;
  static const int _jobObjectLimitKillOnJobClose = 0x00002000;
  static const int _processTerminate = 0x0001;
  static const int _processSetQuota = 0x0100;
  static const int _heapZeroMemory = 0x00000008;

  final _Kernel32JobBindings? _kernel32;
  int _jobHandle;

  bool get isSupported => Platform.isWindows;

  bool get isActive => _kernel32 != null && _jobHandle != 0;

  @visibleForTesting
  int get handleForTest => _jobHandle;

  /// Creates an active `KILL_ON_JOB_CLOSE` Job Object on Windows, or a safe
  /// no-op instance on non-Windows platforms / if Win32 setup fails.
  static WindowsJobObject create() {
    if (!Platform.isWindows) {
      return WindowsJobObject._noop();
    }
    try {
      final k32 = _Kernel32JobBindings();
      final job = k32.createJobObjectW(nullptr, nullptr);
      if (job == 0) {
        return WindowsJobObject._noop();
      }
      final heap = k32.getProcessHeap();
      if (heap == 0) {
        k32.closeHandle(job);
        return WindowsJobObject._noop();
      }
      final infoSize = sizeOf<_JobObjectExtendedLimitInformation>();
      final infoPtr = k32.heapAlloc(heap, _heapZeroMemory, infoSize);
      if (infoPtr == nullptr) {
        k32.closeHandle(job);
        return WindowsJobObject._noop();
      }
      try {
        final info = infoPtr.cast<_JobObjectExtendedLimitInformation>();
        info.ref.basicLimitInformation.limitFlags =
            _jobObjectLimitKillOnJobClose;
        final ok = k32.setInformationJobObject(
          job,
          _jobObjectExtendedLimitInformationClass,
          infoPtr,
          infoSize,
        );
        if (ok == 0) {
          k32.closeHandle(job);
          return WindowsJobObject._noop();
        }
      } finally {
        k32.heapFree(heap, 0, infoPtr);
      }
      return WindowsJobObject._(k32, job);
    } catch (_) {
      return WindowsJobObject._noop();
    }
  }

  /// Assigns process [pid] to this job object. Returns `true` when assigned.
  bool assignPid(int pid) {
    final k32 = _kernel32;
    if (k32 == null || _jobHandle == 0 || pid <= 0) return false;
    final procHandle = k32.openProcess(
      _processSetQuota | _processTerminate,
      0,
      pid,
    );
    if (procHandle == 0) return false;
    try {
      return k32.assignProcessToJobObject(_jobHandle, procHandle) != 0;
    } catch (_) {
      return false;
    } finally {
      k32.closeHandle(procHandle);
    }
  }

  /// Closes the underlying Win32 Job Object handle (idempotent).
  void close() {
    final k32 = _kernel32;
    if (k32 == null || _jobHandle == 0) return;
    final handle = _jobHandle;
    _jobHandle = 0;
    try {
      k32.closeHandle(handle);
    } catch (_) {}
  }

  @visibleForTesting
  void dispose() => close();
}

class _Kernel32JobBindings {
  _Kernel32JobBindings() : _lib = DynamicLibrary.open('kernel32.dll') {
    createJobObjectW = _lib
        .lookupFunction<_CreateJobObjectWNative, _CreateJobObjectWDart>(
          'CreateJobObjectW',
        );
    setInformationJobObject = _lib
        .lookupFunction<
          _SetInformationJobObjectNative,
          _SetInformationJobObjectDart
        >('SetInformationJobObject');
    openProcess = _lib.lookupFunction<_OpenProcessNative, _OpenProcessDart>(
      'OpenProcess',
    );
    assignProcessToJobObject = _lib
        .lookupFunction<
          _AssignProcessToJobObjectNative,
          _AssignProcessToJobObjectDart
        >('AssignProcessToJobObject');
    closeHandle = _lib.lookupFunction<_CloseHandleNative, _CloseHandleDart>(
      'CloseHandle',
    );
    getProcessHeap = _lib
        .lookupFunction<_GetProcessHeapNative, _GetProcessHeapDart>(
          'GetProcessHeap',
        );
    heapAlloc = _lib.lookupFunction<_HeapAllocNative, _HeapAllocDart>(
      'HeapAlloc',
    );
    heapFree = _lib.lookupFunction<_HeapFreeNative, _HeapFreeDart>('HeapFree');
  }

  final DynamicLibrary _lib;
  late final _CreateJobObjectWDart createJobObjectW;
  late final _SetInformationJobObjectDart setInformationJobObject;
  late final _OpenProcessDart openProcess;
  late final _AssignProcessToJobObjectDart assignProcessToJobObject;
  late final _CloseHandleDart closeHandle;
  late final _GetProcessHeapDart getProcessHeap;
  late final _HeapAllocDart heapAlloc;
  late final _HeapFreeDart heapFree;
}

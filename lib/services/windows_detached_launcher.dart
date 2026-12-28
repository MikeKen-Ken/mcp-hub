import 'dart:ffi';
import 'dart:io';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:path/path.dart' as p;

final class _StartupInfoW extends Struct {
  @Uint32()
  external int cb;

  external Pointer<Uint16> lpReserved;
  external Pointer<Uint16> lpDesktop;
  external Pointer<Uint16> lpTitle;

  @Uint32()
  external int dwX;

  @Uint32()
  external int dwY;

  @Uint32()
  external int dwXSize;

  @Uint32()
  external int dwYSize;

  @Uint32()
  external int dwXCountChars;

  @Uint32()
  external int dwYCountChars;

  @Uint32()
  external int dwFillAttribute;

  @Uint32()
  external int dwFlags;

  @Uint16()
  external int wShowWindow;

  @Uint16()
  external int cbReserved2;

  external Pointer<Uint8> lpReserved2;

  @IntPtr()
  external int hStdInput;

  @IntPtr()
  external int hStdOutput;

  @IntPtr()
  external int hStdError;
}

final class _ProcessInformation extends Struct {
  @IntPtr()
  external int hProcess;

  @IntPtr()
  external int hThread;

  @Uint32()
  external int dwProcessId;

  @Uint32()
  external int dwThreadId;
}

typedef _CreateProcessWNative =
    Int32 Function(
      Pointer<Uint16> lpApplicationName,
      Pointer<Uint16> lpCommandLine,
      Pointer<Void> lpProcessAttributes,
      Pointer<Void> lpThreadAttributes,
      Int32 bInheritHandles,
      Uint32 dwCreationFlags,
      Pointer<Void> lpEnvironment,
      Pointer<Uint16> lpCurrentDirectory,
      Pointer<_StartupInfoW> lpStartupInfo,
      Pointer<_ProcessInformation> lpProcessInformation,
    );
typedef _CreateProcessWDart =
    int Function(
      Pointer<Uint16> lpApplicationName,
      Pointer<Uint16> lpCommandLine,
      Pointer<Void> lpProcessAttributes,
      Pointer<Void> lpThreadAttributes,
      int bInheritHandles,
      int dwCreationFlags,
      Pointer<Void> lpEnvironment,
      Pointer<Uint16> lpCurrentDirectory,
      Pointer<_StartupInfoW> lpStartupInfo,
      Pointer<_ProcessInformation> lpProcessInformation,
    );

typedef _WaitForSingleObjectNative =
    Uint32 Function(IntPtr hHandle, Uint32 dwMilliseconds);
typedef _WaitForSingleObjectDart = int Function(int hHandle, int dwMilliseconds);

typedef _GetExitCodeProcessNative =
    Int32 Function(IntPtr hProcess, Pointer<Uint32> lpExitCode);
typedef _GetExitCodeProcessDart =
    int Function(int hProcess, Pointer<Uint32> lpExitCode);

typedef _GetLastErrorNative = Uint32 Function();
typedef _GetLastErrorDart = int Function();

typedef _CloseHandleNative = Int32 Function(IntPtr hObject);
typedef _CloseHandleDart = int Function(int hObject);

typedef _GetProcessHeapNative = IntPtr Function();
typedef _GetProcessHeapDart = int Function();

typedef _HeapAllocNative =
    Pointer<Void> Function(IntPtr hHeap, Uint32 dwFlags, Size dwBytes);
typedef _HeapAllocDart =
    Pointer<Void> Function(int hHeap, int dwFlags, int dwBytes);

typedef _HeapFreeNative =
    Int32 Function(IntPtr hHeap, Uint32 dwFlags, Pointer<Void> lpMem);
typedef _HeapFreeDart =
    int Function(int hHeap, int dwFlags, Pointer<Void> lpMem);

/// Formats a single argument using Windows `CommandLineToArgvW` / CRT rules.
@visibleForTesting
String quoteWindowsArgument(String arg) {
  if (arg.contains('\u0000')) {
    throw ArgumentError.value(arg, 'arg', 'Argument must not contain NUL');
  }
  if (arg.isEmpty) {
    return '""';
  }
  final needsQuoting = arg.codeUnits.any(
    (c) =>
        c == 0x20 || // space
        c == 0x09 || // \t
        c == 0x0A || // \n
        c == 0x0D || // \r
        c == 0x0B || // \v
        c == 0x22, // "
  );
  if (!needsQuoting) {
    return arg;
  }

  final buf = StringBuffer('"');
  var backslashes = 0;
  for (var i = 0; i < arg.length; i++) {
    final ch = arg[i];
    if (ch == r'\') {
      backslashes++;
    } else if (ch == '"') {
      buf.write(r'\' * (backslashes * 2 + 1));
      buf.write('"');
      backslashes = 0;
    } else {
      if (backslashes > 0) {
        buf.write(r'\' * backslashes);
        backslashes = 0;
      }
      buf.write(ch);
    }
  }
  if (backslashes > 0) {
    buf.write(r'\' * (backslashes * 2));
  }
  buf.write('"');
  return buf.toString();
}

/// Builds a Windows command line string for `CreateProcessW`.
@visibleForTesting
String buildWindowsCommandLine(String executable, List<String> arguments) {
  if (executable.contains('\u0000')) {
    throw ArgumentError.value(
      executable,
      'executable',
      'Executable path must not contain NUL',
    );
  }
  final parts = <String>[
    quoteWindowsArgument(executable),
    for (final arg in arguments) quoteWindowsArgument(arg),
  ];
  return parts.join(' ');
}

/// Handle to a process launched via [WindowsDetachedLauncher.launchHidden].
class WindowsLaunchedProcess {
  WindowsLaunchedProcess._(this._kernel32, this.pid, this._processHandle)
    : _exitCodeProvider = null,
      _onClose = null,
      _isTestStub = false;

  @visibleForTesting
  WindowsLaunchedProcess.forTest({
    required this.pid,
    int? Function()? exitCodeProvider,
    void Function()? onClose,
  }) : _kernel32 = null,
       _processHandle = 0,
       // ignore: prefer_initializing_formals
       _exitCodeProvider = exitCodeProvider,
       // ignore: prefer_initializing_formals
       _onClose = onClose,
       _isTestStub = true;

  static const int _waitObject0 = 0x00000000;
  static const int _waitTimeout = 0x00000102;
  static const int _heapZeroMemory = 0x00000008;

  final _Kernel32ProcessBindings? _kernel32;
  final int pid;
  int _processHandle;
  final int? Function()? _exitCodeProvider;
  final void Function()? _onClose;
  final bool _isTestStub;
  bool _closed = false;

  /// Returns `true` when the launched process is still running.
  bool get isAlive => exitCodeIfExited() == null;

  /// Returns the process exit code if it has already exited, or `null` if it
  /// is still running (or its handle is already closed / state unavailable).
  int? exitCodeIfExited() {
    if (_closed) return null;
    if (_isTestStub) {
      return _exitCodeProvider?.call();
    }
    final k32 = _kernel32;
    final handle = _processHandle;
    if (k32 == null || handle == 0) return null;

    final waitResult = k32.waitForSingleObject(handle, 0);
    if (waitResult == _waitTimeout) {
      return null;
    }
    if (waitResult != _waitObject0) {
      return null;
    }
    final heap = k32.getProcessHeap();
    if (heap == 0) return null;
    final codePtr = k32
        .heapAlloc(heap, _heapZeroMemory, sizeOf<Uint32>())
        .cast<Uint32>();
    if (codePtr == nullptr) return null;
    try {
      final ok = k32.getExitCodeProcess(handle, codePtr);
      return ok != 0 ? codePtr.value : null;
    } finally {
      k32.heapFree(heap, 0, codePtr.cast<Void>());
    }
  }

  /// Releases the underlying Win32 process handle (idempotent).
  void closeHandle() {
    if (_closed) return;
    _closed = true;
    if (_isTestStub) {
      _onClose?.call();
      return;
    }
    final k32 = _kernel32;
    final handle = _processHandle;
    _processHandle = 0;
    if (k32 != null && handle != 0) {
      try {
        k32.closeHandle(handle);
      } catch (_) {}
    }
  }
}

/// Pure `dart:ffi` launcher using Win32 `CreateProcessW` with
/// `CREATE_NO_WINDOW | CREATE_NEW_PROCESS_GROUP` (and attempting
/// `CREATE_BREAKAWAY_FROM_JOB` first with fallback without breakaway).
///
/// Unlike Dart's `ProcessStartMode.detached` on Windows (which passes
/// `DETACHED_PROCESS`), this keeps Windows PowerShell 5.1 running reliably
/// without flashing a console window, inheriting parent handles, or going
/// through `cmd.exe` metacharacter parsing.
class WindowsDetachedLauncher {
  WindowsDetachedLauncher._();

  static const int _createNoWindow = 0x08000000;
  static const int _createNewProcessGroup = 0x00000200;
  static const int _createBreakawayFromJob = 0x01000000;
  static const int _startfUseShowWindow = 0x00000001;
  static const int _swHide = 0;
  static const int _heapZeroMemory = 0x00000008;

  static Pointer<Uint16> _allocUtf16(
    _Kernel32ProcessBindings k32,
    int heap,
    String value,
  ) {
    final lengthWithNull = value.length + 1;
    final raw = k32.heapAlloc(heap, _heapZeroMemory, lengthWithNull * 2);
    if (raw == nullptr) {
      throw StateError('HeapAlloc failed while allocating UTF-16 buffer');
    }
    final ptr = raw.cast<Uint16>();
    final units = ptr.asTypedList(lengthWithNull);
    final src = value.codeUnits;
    for (var i = 0; i < src.length; i++) {
      units[i] = src[i];
    }
    units[src.length] = 0;
    return ptr;
  }

  static void _freeIfNonNull(
    _Kernel32ProcessBindings k32,
    int heap,
    Pointer<NativeType> ptr,
  ) {
    if (ptr != nullptr) {
      k32.heapFree(heap, 0, ptr.cast<Void>());
    }
  }

  /// Launches [executable] with [arguments] hidden and detached from the
  /// current console and handle table.
  static WindowsLaunchedProcess launchHidden(
    String executable,
    List<String> arguments, {
    String? workingDirectory,
  }) {
    if (!Platform.isWindows) {
      throw UnsupportedError(
        'WindowsDetachedLauncher is only supported on Windows',
      );
    }
    final cmdLine = buildWindowsCommandLine(executable, arguments);
    final k32 = _Kernel32ProcessBindings();
    final heap = k32.getProcessHeap();
    if (heap == 0) {
      throw ProcessException(
        executable,
        arguments,
        'GetProcessHeap returned null',
      );
    }

    var appNamePtr = Pointer<Uint16>.fromAddress(0);
    var cmdLinePtr = Pointer<Uint16>.fromAddress(0);
    var cwdPtr = Pointer<Uint16>.fromAddress(0);
    var siPtr = Pointer<_StartupInfoW>.fromAddress(0);
    var piPtr = Pointer<_ProcessInformation>.fromAddress(0);

    try {
      if (p.windows.isAbsolute(executable)) {
        appNamePtr = _allocUtf16(k32, heap, executable);
      }
      if (workingDirectory != null && workingDirectory.isNotEmpty) {
        cwdPtr = _allocUtf16(k32, heap, workingDirectory);
      }
      siPtr = k32
          .heapAlloc(heap, _heapZeroMemory, sizeOf<_StartupInfoW>())
          .cast<_StartupInfoW>();
      if (siPtr == nullptr) {
        throw StateError('HeapAlloc failed for STARTUPINFOW');
      }
      siPtr.ref.cb = sizeOf<_StartupInfoW>();
      siPtr.ref.dwFlags = _startfUseShowWindow;
      siPtr.ref.wShowWindow = _swHide;

      piPtr = k32
          .heapAlloc(heap, _heapZeroMemory, sizeOf<_ProcessInformation>())
          .cast<_ProcessInformation>();
      if (piPtr == nullptr) {
        throw StateError('HeapAlloc failed for PROCESS_INFORMATION');
      }

      const baseFlags = _createNoWindow | _createNewProcessGroup;
      cmdLinePtr = _allocUtf16(k32, heap, cmdLine);
      var ok = k32.createProcessW(
        appNamePtr,
        cmdLinePtr,
        nullptr,
        nullptr,
        0,
        baseFlags | _createBreakawayFromJob,
        nullptr,
        cwdPtr,
        siPtr,
        piPtr,
      );

      if (ok == 0) {
        // Retry with a fresh writable command line buffer and zeroed PI struct
        // without CREATE_BREAKAWAY_FROM_JOB (some parent Jobs forbid breakaway).
        _freeIfNonNull(k32, heap, cmdLinePtr);
        cmdLinePtr = _allocUtf16(k32, heap, cmdLine);
        piPtr.ref.hProcess = 0;
        piPtr.ref.hThread = 0;
        piPtr.ref.dwProcessId = 0;
        piPtr.ref.dwThreadId = 0;
        ok = k32.createProcessW(
          appNamePtr,
          cmdLinePtr,
          nullptr,
          nullptr,
          0,
          baseFlags,
          nullptr,
          cwdPtr,
          siPtr,
          piPtr,
        );
      }

      if (ok == 0) {
        final err = k32.getLastError();
        throw ProcessException(
          executable,
          arguments,
          'CreateProcessW failed (Win32 error $err)',
          err,
        );
      }

      final hThread = piPtr.ref.hThread;
      if (hThread != 0) {
        k32.closeHandle(hThread);
      }
      return WindowsLaunchedProcess._(
        k32,
        piPtr.ref.dwProcessId,
        piPtr.ref.hProcess,
      );
    } finally {
      _freeIfNonNull(k32, heap, appNamePtr);
      _freeIfNonNull(k32, heap, cmdLinePtr);
      _freeIfNonNull(k32, heap, cwdPtr);
      _freeIfNonNull(k32, heap, siPtr);
      _freeIfNonNull(k32, heap, piPtr);
    }
  }
}

class _Kernel32ProcessBindings {
  _Kernel32ProcessBindings() : _lib = DynamicLibrary.open('kernel32.dll') {
    createProcessW = _lib
        .lookupFunction<_CreateProcessWNative, _CreateProcessWDart>(
          'CreateProcessW',
        );
    waitForSingleObject = _lib
        .lookupFunction<_WaitForSingleObjectNative, _WaitForSingleObjectDart>(
          'WaitForSingleObject',
        );
    getExitCodeProcess = _lib
        .lookupFunction<_GetExitCodeProcessNative, _GetExitCodeProcessDart>(
          'GetExitCodeProcess',
        );
    getLastError = _lib.lookupFunction<_GetLastErrorNative, _GetLastErrorDart>(
      'GetLastError',
    );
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
  late final _CreateProcessWDart createProcessW;
  late final _WaitForSingleObjectDart waitForSingleObject;
  late final _GetExitCodeProcessDart getExitCodeProcess;
  late final _GetLastErrorDart getLastError;
  late final _CloseHandleDart closeHandle;
  late final _GetProcessHeapDart getProcessHeap;
  late final _HeapAllocDart heapAlloc;
  late final _HeapFreeDart heapFree;
}

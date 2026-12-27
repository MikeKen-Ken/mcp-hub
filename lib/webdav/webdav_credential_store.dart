import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

/// Platform abstraction for storing the WebDAV password outside plaintext
/// `SharedPreferences`.
abstract interface class WebDavCredentialStore {
  Future<String?> readPassword(String accountKey);

  Future<void> writePassword(String accountKey, String password);

  Future<void> deletePassword(String accountKey);

  static const String targetPrefix = 'AgentHub/WebDAV/';

  static String targetNameFor(String accountKey) => '$targetPrefix$accountKey';

  /// Creates the default credential store for the current runtime.
  ///
  /// Under `flutter test` (`FLUTTER_TEST` env var), always returns a fresh
  /// per-instance [InMemoryWebDavCredentialStore] so tests never touch the OS
  /// credential manager or leak state across test cases.
  static WebDavCredentialStore createDefault() {
    if (Platform.environment.containsKey('FLUTTER_TEST')) {
      return InMemoryWebDavCredentialStore();
    }
    if (Platform.isWindows) {
      return Win32CredentialStore();
    }
    if (Platform.isMacOS || Platform.isLinux) {
      return PosixCredentialStore();
    }
    return InMemoryWebDavCredentialStore();
  }
}

/// Per-instance in-memory store for tests and unsupported platforms.
class InMemoryWebDavCredentialStore implements WebDavCredentialStore {
  final Map<String, String> _passwords = <String, String>{};

  @override
  Future<String?> readPassword(String accountKey) async =>
      _passwords[accountKey];

  @override
  Future<void> writePassword(String accountKey, String password) async {
    if (password.isEmpty) {
      _passwords.remove(accountKey);
      return;
    }
    _passwords[accountKey] = password;
  }

  @override
  Future<void> deletePassword(String accountKey) async {
    _passwords.remove(accountKey);
  }
}

final class _FileTime extends Struct {
  @Uint32()
  external int dwLowDateTime;

  @Uint32()
  external int dwHighDateTime;
}

final class _CredentialW extends Struct {
  @Uint32()
  external int flags;

  @Uint32()
  external int type;

  external Pointer<Uint16> targetName;
  external Pointer<Uint16> comment;
  external _FileTime lastWritten;

  @Uint32()
  external int credentialBlobSize;

  external Pointer<Uint8> credentialBlob;

  @Uint32()
  external int persist;

  @Uint32()
  external int attributeCount;

  external Pointer<Void> attributes;
  external Pointer<Uint16> targetAlias;
  external Pointer<Uint16> userName;
}

class _Win32CredBindings {
  _Win32CredBindings()
    : _advapi32 = DynamicLibrary.open('advapi32.dll'),
      _kernel32 = DynamicLibrary.open('kernel32.dll') {
    credReadW = _advapi32
        .lookupFunction<
          Int32 Function(
            Pointer<Uint16>,
            Uint32,
            Uint32,
            Pointer<Pointer<_CredentialW>>,
          ),
          int Function(
            Pointer<Uint16>,
            int,
            int,
            Pointer<Pointer<_CredentialW>>,
          )
        >('CredReadW');
    credWriteW = _advapi32
        .lookupFunction<
          Int32 Function(Pointer<_CredentialW>, Uint32),
          int Function(Pointer<_CredentialW>, int)
        >('CredWriteW');
    credDeleteW = _advapi32
        .lookupFunction<
          Int32 Function(Pointer<Uint16>, Uint32, Uint32),
          int Function(Pointer<Uint16>, int, int)
        >('CredDeleteW');
    credFree = _advapi32
        .lookupFunction<
          Void Function(Pointer<Void>),
          void Function(Pointer<Void>)
        >('CredFree');

    getProcessHeap = _kernel32
        .lookupFunction<Pointer<Void> Function(), Pointer<Void> Function()>(
          'GetProcessHeap',
        );
    heapAlloc = _kernel32
        .lookupFunction<
          Pointer<Void> Function(Pointer<Void>, Uint32, Size),
          Pointer<Void> Function(Pointer<Void>, int, int)
        >('HeapAlloc');
    heapFree = _kernel32
        .lookupFunction<
          Int32 Function(Pointer<Void>, Uint32, Pointer<Void>),
          int Function(Pointer<Void>, int, Pointer<Void>)
        >('HeapFree');
    getLastError = _kernel32.lookupFunction<Uint32 Function(), int Function()>(
      'GetLastError',
    );
  }

  final DynamicLibrary _advapi32;
  final DynamicLibrary _kernel32;

  late final int Function(
    Pointer<Uint16> targetName,
    int type,
    int flags,
    Pointer<Pointer<_CredentialW>> credential,
  )
  credReadW;
  late final int Function(Pointer<_CredentialW> credential, int flags)
  credWriteW;
  late final int Function(Pointer<Uint16> targetName, int type, int flags)
  credDeleteW;
  late final void Function(Pointer<Void> buffer) credFree;

  late final Pointer<Void> Function() getProcessHeap;
  late final Pointer<Void> Function(Pointer<Void> heap, int flags, int bytes)
  heapAlloc;
  late final int Function(Pointer<Void> heap, int flags, Pointer<Void> mem)
  heapFree;
  late final int Function() getLastError;
}

/// Pure `dart:ffi` Windows Credential Manager store (`advapi32.dll` + `kernel32.dll`).
class Win32CredentialStore implements WebDavCredentialStore {
  static const int _credTypeGeneric = 1;
  static const int _credPersistLocalMachine = 2;
  static const int _errorNotFound = 1168;
  static const int _heapZeroMemory = 0x00000008;

  _Win32CredBindings? _cachedBindings;

  _Win32CredBindings get _bindings => _cachedBindings ??= _Win32CredBindings();

  @override
  Future<String?> readPassword(String accountKey) async {
    final b = _bindings;
    final heap = b.getProcessHeap();
    final targetPtr = _allocUtf16(
      b,
      heap,
      WebDavCredentialStore.targetNameFor(accountKey),
    );
    final outPtr = b
        .heapAlloc(heap, _heapZeroMemory, sizeOf<Pointer<_CredentialW>>())
        .cast<Pointer<_CredentialW>>();
    if (outPtr == nullptr) {
      _freePtr(b, heap, targetPtr.cast<Void>());
      throw StateError('HeapAlloc failed reading Windows credential');
    }

    try {
      final ok = b.credReadW(targetPtr, _credTypeGeneric, 0, outPtr);
      if (ok == 0) {
        final err = b.getLastError();
        if (err == _errorNotFound) return null;
        throw StateError('CredReadW failed (Win32 error $err)');
      }

      final credPtr = outPtr.value;
      if (credPtr == nullptr) return null;
      try {
        final size = credPtr.ref.credentialBlobSize;
        final blob = credPtr.ref.credentialBlob;
        if (size == 0 || blob == nullptr) return '';
        final raw = blob.asTypedList(size);
        if (size.isOdd) {
          return utf8.decode(raw, allowMalformed: true);
        }
        final units = Uint16List(size ~/ 2);
        for (var i = 0; i < units.length; i++) {
          units[i] = raw[i * 2] | (raw[i * 2 + 1] << 8);
        }
        return String.fromCharCodes(units);
      } finally {
        b.credFree(credPtr.cast<Void>());
      }
    } finally {
      _freePtr(b, heap, outPtr.cast<Void>());
      _freePtr(b, heap, targetPtr.cast<Void>());
    }
  }

  @override
  Future<void> writePassword(String accountKey, String password) async {
    if (password.isEmpty) {
      await deletePassword(accountKey);
      return;
    }

    final b = _bindings;
    final heap = b.getProcessHeap();
    final targetName = WebDavCredentialStore.targetNameFor(accountKey);
    final units = password.codeUnits;
    final blobBytes = Uint8List(units.length * 2);
    for (var i = 0; i < units.length; i++) {
      final unit = units[i];
      blobBytes[i * 2] = unit & 0xff;
      blobBytes[i * 2 + 1] = (unit >> 8) & 0xff;
    }

    final targetPtr = _allocUtf16(b, heap, targetName);
    final userPtr = _allocUtf16(b, heap, accountKey);
    final blobPtr = _allocBytes(b, heap, blobBytes);
    final credPtr = b
        .heapAlloc(heap, _heapZeroMemory, sizeOf<_CredentialW>())
        .cast<_CredentialW>();
    if (credPtr == nullptr) {
      _freePtr(b, heap, blobPtr.cast<Void>());
      _freePtr(b, heap, userPtr.cast<Void>());
      _freePtr(b, heap, targetPtr.cast<Void>());
      throw StateError('HeapAlloc failed creating CREDENTIALW struct');
    }

    try {
      credPtr.ref
        ..flags = 0
        ..type = _credTypeGeneric
        ..targetName = targetPtr
        ..userName = userPtr
        ..credentialBlobSize = blobBytes.length
        ..credentialBlob = blobPtr
        ..persist = _credPersistLocalMachine;

      final ok = b.credWriteW(credPtr, 0);
      if (ok == 0) {
        final err = b.getLastError();
        throw StateError('CredWriteW failed (Win32 error $err)');
      }
    } finally {
      _freePtr(b, heap, credPtr.cast<Void>());
      _freePtr(b, heap, blobPtr.cast<Void>());
      _freePtr(b, heap, userPtr.cast<Void>());
      _freePtr(b, heap, targetPtr.cast<Void>());
    }
  }

  @override
  Future<void> deletePassword(String accountKey) async {
    final b = _bindings;
    final heap = b.getProcessHeap();
    final targetPtr = _allocUtf16(
      b,
      heap,
      WebDavCredentialStore.targetNameFor(accountKey),
    );
    try {
      final ok = b.credDeleteW(targetPtr, _credTypeGeneric, 0);
      if (ok == 0) {
        final err = b.getLastError();
        if (err != _errorNotFound) {
          throw StateError('CredDeleteW failed (Win32 error $err)');
        }
      }
    } finally {
      _freePtr(b, heap, targetPtr.cast<Void>());
    }
  }

  static Pointer<Uint16> _allocUtf16(
    _Win32CredBindings b,
    Pointer<Void> heap,
    String value,
  ) {
    final units = value.codeUnits;
    final byteLength = (units.length + 1) * 2;
    final ptr = b.heapAlloc(heap, _heapZeroMemory, byteLength).cast<Uint16>();
    if (ptr == nullptr) {
      throw StateError('HeapAlloc failed allocating UTF-16 string');
    }
    final view = ptr.asTypedList(units.length + 1);
    view.setAll(0, units);
    view[units.length] = 0;
    return ptr;
  }

  static Pointer<Uint8> _allocBytes(
    _Win32CredBindings b,
    Pointer<Void> heap,
    Uint8List bytes,
  ) {
    if (bytes.isEmpty) return nullptr.cast<Uint8>();
    final ptr = b.heapAlloc(heap, _heapZeroMemory, bytes.length).cast<Uint8>();
    if (ptr == nullptr) {
      throw StateError('HeapAlloc failed allocating byte buffer');
    }
    ptr.asTypedList(bytes.length).setAll(0, bytes);
    return ptr;
  }

  static void _freePtr(
    _Win32CredBindings b,
    Pointer<Void> heap,
    Pointer<Void> ptr,
  ) {
    if (ptr != nullptr) {
      b.heapFree(heap, 0, ptr);
    }
  }
}

/// POSIX keyring fallback (`security` on macOS, `secret-tool` on Linux).
///
/// Falls back gracefully to `null` / no-op if the CLI tool or desktop keyring
/// daemon is unavailable.
class PosixCredentialStore implements WebDavCredentialStore {
  static const String _serviceName = 'AgentHub/WebDAV';

  @override
  Future<String?> readPassword(String accountKey) async {
    try {
      if (Platform.isMacOS) {
        final res = await Process.run('security', [
          'find-generic-password',
          '-s',
          _serviceName,
          '-a',
          accountKey,
          '-w',
        ]);
        if (res.exitCode != 0) return null;
        return (res.stdout as String).replaceAll(RegExp(r'[\r\n]+$'), '');
      }
      if (Platform.isLinux) {
        final res = await Process.run('secret-tool', [
          'lookup',
          'service',
          _serviceName,
          'account',
          accountKey,
        ]);
        if (res.exitCode != 0) return null;
        return (res.stdout as String).replaceAll(RegExp(r'[\r\n]+$'), '');
      }
    } catch (_) {
      return null;
    }
    return null;
  }

  @override
  Future<void> writePassword(String accountKey, String password) async {
    if (password.isEmpty) {
      await deletePassword(accountKey);
      return;
    }
    try {
      if (Platform.isMacOS) {
        await Process.run('security', [
          'add-generic-password',
          '-U',
          '-s',
          _serviceName,
          '-a',
          accountKey,
          '-w',
          password,
        ]);
        return;
      }
      if (Platform.isLinux) {
        final proc = await Process.start('secret-tool', [
          'store',
          '--label=AgentHub WebDAV ($accountKey)',
          'service',
          _serviceName,
          'account',
          accountKey,
        ]);
        proc.stdin.write('$password\n');
        await proc.stdin.close();
        await proc.exitCode;
      }
    } catch (_) {
      // Graceful fallback when desktop keyring is unavailable (e.g. headless CI).
    }
  }

  @override
  Future<void> deletePassword(String accountKey) async {
    try {
      if (Platform.isMacOS) {
        await Process.run('security', [
          'delete-generic-password',
          '-s',
          _serviceName,
          '-a',
          accountKey,
        ]);
        return;
      }
      if (Platform.isLinux) {
        await Process.run('secret-tool', [
          'clear',
          'service',
          _serviceName,
          'account',
          accountKey,
        ]);
      }
    } catch (_) {
      // Graceful fallback when desktop keyring is unavailable.
    }
  }
}

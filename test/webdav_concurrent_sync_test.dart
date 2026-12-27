import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:mcp_hub/common/agent_platforms.dart';
import 'package:mcp_hub/controllers/hub_controller.dart';
import 'package:mcp_hub/features/operation_logs/operation_logs.dart';
import 'package:mcp_hub/models/mcp_server_entry.dart';
import 'package:mcp_hub/models/mcp_transport.dart';
import 'package:mcp_hub/services/hub_mcp_constants.dart';
import 'package:mcp_hub/services/mcp_catalog_store.dart';
import 'package:mcp_hub/services/mcp_client_configurator.dart';
import 'package:mcp_hub/services/mcp_paths_io.dart';
import 'package:mcp_hub/services/mcp_repo_service.dart';
import 'package:mcp_hub/webdav/catalog_sync_base_store.dart';
import 'package:mcp_hub/webdav/catalog_sync_document.dart';
import 'package:mcp_hub/webdav/catalog_zip_codec.dart';
import 'package:mcp_hub/webdav/package_sync_state_store.dart';
import 'package:mcp_hub/webdav/package_version_store.dart';
import 'package:mcp_hub/webdav/webdav_config.dart';
import 'package:mcp_hub/webdav/webdav_sync_service.dart';
import 'package:mcp_hub/webdav/webdav_zip_paths.dart';
import 'package:mcp_hub/webdav/webdav_zip_transfer.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:webdav_client/webdav_client.dart' as wd;

class _StoredRemoteFile {
  _StoredRemoteFile({
    required this.bytes,
    required this.etag,
    required this.mTime,
  });

  final Uint8List bytes;
  final String etag;
  final DateTime mTime;
}

class _PutRecord {
  _PutRecord({
    required this.path,
    required this.ifMatch,
    required this.ifNoneMatch,
    required this.statusCode,
  });

  final String path;
  final String? ifMatch;
  final String? ifNoneMatch;
  final int statusCode;
}

/// 真实本地 HTTP WebDAV 测试服务器：支持 OPTIONS/MKCOL/PROPFIND/GET/PUT 与 412 校验。
class _FakeHttpWebDavServer {
  _FakeHttpWebDavServer._(this._server);

  final HttpServer _server;
  final Map<String, _StoredRemoteFile> files = {};
  final List<_PutRecord> putHistory = [];
  int _rev = 0;
  bool weakEtags = false;
  bool forceAlways412 = false;
  Future<void> Function(
    _FakeHttpWebDavServer server,
    String path,
    HttpRequest request,
  )?
  onBeforePut;

  int get port => _server.port;
  String get baseUrl => 'http://127.0.0.1:$port/';

  static Future<_FakeHttpWebDavServer> start() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final wrapper = _FakeHttpWebDavServer._(server);
    server.listen(wrapper._handle);
    return wrapper;
  }

  Future<void> close() => _server.close(force: true);

  String nextEtag() {
    _rev += 1;
    return weakEtags ? 'W/"weak-$_rev"' : '"etag-$_rev"';
  }

  Future<void> _handle(HttpRequest req) async {
    final rawPath = req.uri.path;
    final normPath = rawPath.replaceAll(RegExp(r'/+$'), '');
    final path = normPath.isEmpty ? '/' : normPath;

    switch (req.method.toUpperCase()) {
      case 'OPTIONS':
        req.response.statusCode = HttpStatus.ok;
        req.response.headers.set('DAV', '1, 2');
        req.response.headers.set(
          'Allow',
          'OPTIONS, GET, PUT, DELETE, MKCOL, PROPFIND',
        );
        await req.response.close();
        return;

      case 'MKCOL':
        req.response.statusCode = HttpStatus.created;
        await req.response.close();
        return;

      case 'PROPFIND':
        final dirPrefix = path == '/' ? '/' : '$path/';
        final buf = StringBuffer()
          ..writeln('<?xml version="1.0" encoding="utf-8"?>')
          ..writeln('<D:multistatus xmlns:D="DAV:">')
          ..writeln('  <D:response>')
          ..writeln('    <D:href>${_xmlEscape(dirPrefix)}</D:href>')
          ..writeln('    <D:propstat>')
          ..writeln('      <D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop>')
          ..writeln('      <D:status>HTTP/1.1 200 OK</D:status>')
          ..writeln('    </D:propstat>')
          ..writeln('  </D:response>');
        for (final entry in files.entries) {
          if (!entry.key.startsWith(dirPrefix)) continue;
          final rest = entry.key.substring(dirPrefix.length);
          if (rest.isEmpty || rest.contains('/')) continue;
          buf
            ..writeln('  <D:response>')
            ..writeln('    <D:href>${_xmlEscape(entry.key)}</D:href>')
            ..writeln('    <D:propstat>')
            ..writeln('      <D:prop>')
            ..writeln('        <D:resourcetype/>')
            ..writeln(
              '        <D:getcontentlength>${entry.value.bytes.length}</D:getcontentlength>',
            )
            ..writeln('        <D:getetag>${_xmlEscape(entry.value.etag)}</D:getetag>')
            ..writeln(
              '        <D:getlastmodified>${HttpDate.format(entry.value.mTime)}</D:getlastmodified>',
            )
            ..writeln('      </D:prop>')
            ..writeln('      <D:status>HTTP/1.1 200 OK</D:status>')
            ..writeln('    </D:propstat>')
            ..writeln('  </D:response>');
        }
        buf.writeln('</D:multistatus>');
        req.response.statusCode = 207;
        req.response.headers.contentType = ContentType('application', 'xml', charset: 'utf-8');
        req.response.write(buf.toString());
        await req.response.close();
        return;

      case 'GET':
        final found = files[path];
        if (found == null) {
          req.response.statusCode = HttpStatus.notFound;
          await req.response.close();
          return;
        }
        req.response.statusCode = HttpStatus.ok;
        req.response.headers.set('ETag', found.etag);
        req.response.add(found.bytes);
        await req.response.close();
        return;

      case 'PUT':
        final bodyBytes = await _readAllBytes(req);
        if (onBeforePut != null) {
          await onBeforePut!(this, path, req);
        }
        final ifNoneMatch = req.headers.value('if-none-match');
        final ifMatch = req.headers.value('if-match');
        final existing = files[path];

        var status = existing == null ? HttpStatus.created : HttpStatus.noContent;
        if (forceAlways412) {
          status = HttpStatus.preconditionFailed;
        } else if (ifNoneMatch != null && ifNoneMatch.trim() == '*') {
          if (existing != null) {
            status = HttpStatus.preconditionFailed;
          }
        } else if (ifMatch != null && ifMatch.trim().isNotEmpty) {
          if (existing == null || existing.etag != ifMatch.trim()) {
            status = HttpStatus.preconditionFailed;
          }
        }

        putHistory.add(
          _PutRecord(
            path: path,
            ifMatch: ifMatch,
            ifNoneMatch: ifNoneMatch,
            statusCode: status,
          ),
        );
        if (status == HttpStatus.preconditionFailed) {
          req.response.statusCode = HttpStatus.preconditionFailed;
          await req.response.close();
          return;
        }
        final newEtag = nextEtag();
        files[path] = _StoredRemoteFile(
          bytes: bodyBytes,
          etag: newEtag,
          mTime: DateTime.now().toUtc(),
        );
        req.response.statusCode = status;
        req.response.headers.set('ETag', newEtag);
        await req.response.close();
        return;

      default:
        req.response.statusCode = HttpStatus.methodNotAllowed;
        await req.response.close();
    }
  }

  static Future<Uint8List> _readAllBytes(HttpRequest req) async {
    final builder = BytesBuilder(copy: false);
    await for (final chunk in req) {
      builder.add(chunk);
    }
    return builder.takeBytes();
  }

  static String _xmlEscape(String input) => input
      .replaceAll('&', '&amp;')
      .replaceAll('<', '&lt;')
      .replaceAll('>', '&gt;')
      .replaceAll('"', '&quot;');
}

class _CountingCloneRepoService extends McpRepoService {
  int cloneCalls = 0;

  @override
  Future<McpRepoCloneResult> clone({
    required String id,
    required String repoUrl,
  }) async {
    cloneCalls += 1;
    return const McpRepoCloneResult(ok: true, message: 'mock cloned');
  }
}

class _MemoryCatalogStore extends McpCatalogStore {
  List<McpServerEntry> stored = [];

  @override
  Future<List<McpServerEntry>> load() async => List.from(stored);

  @override
  Future<void> save(List<McpServerEntry> servers) async {
    stored = List.from(servers);
  }
}

class _MemoryWebDavConfigStore extends WebDavConfigStore {
  _MemoryWebDavConfigStore(this.config);

  WebDavConfig config;

  @override
  Future<WebDavConfig> load() async => config;

  @override
  Future<void> save(WebDavConfig next) async {
    config = next;
  }
}

class _GatedCatalogTransfer extends WebDavZipTransfer {
  _GatedCatalogTransfer({
    required this.downloadStarted,
    required this.releaseDownload,
  });

  final Completer<void> downloadStarted;
  final Completer<void> releaseDownload;
  final Map<String, Uint8List> remoteFiles = {};
  final wd.Client _stubClient = _StubClient();
  bool _gatedFirst = false;

  @override
  wd.Client? clientFor(WebDavConfig config) =>
      config.isConfigured ? _stubClient : null;

  @override
  Future<RemoteFileStat?> readRemoteStat({
    required wd.Client client,
    required String remotePath,
    bool forceRefresh = false,
  }) async {
    final data = remoteFiles[remotePath];
    if (data == null) return null;
    return RemoteFileStat(eTag: '"etag-${data.length}"', size: data.length);
  }

  @override
  Future<Uint8List?> downloadBytes({
    required wd.Client client,
    required String remotePath,
  }) async {
    if (!_gatedFirst) {
      _gatedFirst = true;
      if (!downloadStarted.isCompleted) downloadStarted.complete();
      await releaseDownload.future;
    }
    final data = remoteFiles[remotePath];
    return data == null ? null : Uint8List.fromList(data);
  }

  @override
  Future<void> uploadBytes({
    required wd.Client client,
    required Uint8List bytes,
    required String remotePath,
  }) async {
    remoteFiles[remotePath] = Uint8List.fromList(bytes);
  }
}

class _StubClient implements wd.Client {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  test('uploadBytesConditional sends If-None-Match/If-Match, throws 412, omits weak ETag, and invalidates dir cache', () async {
    final server = await _FakeHttpWebDavServer.start();
    addTearDown(server.close);

    final transfer = WebDavZipTransfer();
    final cfg = WebDavConfig(
      enabled: true,
      serverUrl: server.baseUrl,
      username: 'u',
      password: 'p',
      remotePath: '/AgentHub',
      autoSync: false,
      autoPull: false,
      pollIntervalSeconds: 60,
      pushDebounceSeconds: 5,
    );
    final client = transfer.clientFor(cfg)!;
    const remotePath = '/AgentHub/catalog.zip';

    // 1. First conditional upload with ifNoneMatch=true succeeds with 201.
    await transfer.uploadBytesConditional(
      client: client,
      bytes: Uint8List.fromList([1, 2, 3]),
      remotePath: remotePath,
      ifNoneMatch: true,
    );
    expect(server.putHistory.last.ifNoneMatch, '*');
    expect(server.putHistory.last.statusCode, HttpStatus.created);

    // Populate dir cache via readRemoteStat, then verify uploadBytesConditional invalidates it.
    final stat1 = await transfer.readRemoteStat(
      client: client,
      remotePath: remotePath,
    );
    expect(stat1?.eTag, '"etag-1"');

    // 2. Second ifNoneMatch=true on existing file triggers HTTP 412 -> WebDavPreconditionFailedException.
    await expectLater(
      transfer.uploadBytesConditional(
        client: client,
        bytes: Uint8List.fromList([4, 5]),
        remotePath: remotePath,
        ifNoneMatch: true,
      ),
      throwsA(isA<WebDavPreconditionFailedException>()),
    );

    // 3. Matching If-Match succeeds and invalidates dir cache.
    await transfer.uploadBytesConditional(
      client: client,
      bytes: Uint8List.fromList([6, 7, 8, 9]),
      remotePath: remotePath,
      expectedETag: stat1!.eTag,
    );
    expect(server.putHistory.last.ifMatch, '"etag-1"');
    expect(server.putHistory.last.statusCode, HttpStatus.noContent);

    final stat2 = await transfer.readRemoteStat(
      client: client,
      remotePath: remotePath,
    );
    expect(stat2?.eTag, '"etag-2"');

    // 4. Stale If-Match throws WebDavPreconditionFailedException.
    await expectLater(
      transfer.uploadBytesConditional(
        client: client,
        bytes: Uint8List.fromList([10]),
        remotePath: remotePath,
        expectedETag: '"etag-1"',
      ),
      throwsA(isA<WebDavPreconditionFailedException>()),
    );

    // 5. Weak ETag (W/"...") must NOT be sent as If-Match.
    await transfer.uploadBytesConditional(
      client: client,
      bytes: Uint8List.fromList([11, 12]),
      remotePath: remotePath,
      expectedETag: 'W/"weak-99"',
    );
    expect(server.putHistory.last.ifMatch, isNull);
    expect(server.putHistory.last.ifNoneMatch, isNull);
  });

  test('interleaved two-machine syncNow resolves HTTP 412 conflict without data loss or split-brain', () async {
    final temp = await Directory.systemTemp.createTemp('webdav_412_interleave_');
    addTearDown(() async => temp.delete(recursive: true));

    final server = await _FakeHttpWebDavServer.start();
    addTearDown(server.close);

    final cfg = WebDavConfig(
      enabled: true,
      serverUrl: server.baseUrl,
      username: 'u',
      password: 'p',
      remotePath: '/AgentHub',
      autoSync: false,
      autoPull: false,
      pollIntervalSeconds: 60,
      pushDebounceSeconds: 5,
    );

    const s0 = SyncableServer(
      id: 'srv-0',
      name: 'Base',
      transport: 'stdio',
      command: 'npx',
      updatedAt: 1000,
    );
    const sA = SyncableServer(
      id: 'srv-a',
      name: 'Machine A',
      transport: 'stdio',
      command: 'node',
      updatedAt: 2000,
    );
    const sB = SyncableServer(
      id: 'srv-b',
      name: 'Machine B',
      transport: 'stdio',
      command: 'uvx',
      updatedAt: 2100,
    );

    final codec = CatalogZipCodec();
    var docA = const CatalogSyncDocument(servers: [s0], updatedAt: 1000);
    var docB = const CatalogSyncDocument(servers: [s0], updatedAt: 1000);

    final baseA = CatalogSyncBaseStore(
      pathProvider: () => p.join(temp.path, 'base_a.json'),
    );
    final baseB = CatalogSyncBaseStore(
      pathProvider: () => p.join(temp.path, 'base_b.json'),
    );

    final syncA = WebDavSyncService(
      loadConfig: () async => cfg,
      loadLocalDocument: () async => docA,
      applyDocument: (d) async => docA = d,
      baseStore: baseA,
      zipTransfer: WebDavZipTransfer(),
      syncStateStore: PackageSyncStateStore(),
      catalogZip: codec,
    );
    final syncB = WebDavSyncService(
      loadConfig: () async => cfg,
      loadLocalDocument: () async => docB,
      applyDocument: (d) async => docB = d,
      baseStore: baseB,
      zipTransfer: WebDavZipTransfer(),
      syncStateStore: PackageSyncStateStore(),
      catalogZip: codec,
    );
    addTearDown(syncA.dispose);
    addTearDown(syncB.dispose);

    // Seed initial shared baseline on server and both machines.
    await syncA.syncNow();
    await syncB.syncNow();
    expect(docA.servers.map((s) => s.id), ['srv-0']);
    expect(docB.servers.map((s) => s.id), ['srv-0']);

    // Both machines diverge offline.
    docA = const CatalogSyncDocument(servers: [s0, sA], updatedAt: 2000);
    docB = const CatalogSyncDocument(servers: [s0, sB], updatedAt: 2100);

    // Inject Machine B's concurrent commit right before Machine A's first conditional PUT!
    var injectedConflict = false;
    final remoteZipPath = WebDavZipPaths.catalogZip(cfg);
    server.onBeforePut = (srv, path, req) async {
      if (!injectedConflict && path == remoteZipPath) {
        injectedConflict = true;
        final bBytes = await codec.encodeDocumentBytes(docB);
        srv.files[remoteZipPath] = _StoredRemoteFile(
          bytes: bBytes,
          etag: srv.nextEtag(),
          mTime: DateTime.now().toUtc(),
        );
      }
    };

    // Machine A runs syncNow(): hits 412 on first PUT, re-reads B's remote, merges {s0, sA, sB}, retries PUT!
    await syncA.syncNow();
    expect(syncA.status, CatalogSyncStatus.success);
    expect(
      server.putHistory.map((r) => r.statusCode),
      containsAllInOrder([HttpStatus.preconditionFailed, HttpStatus.noContent]),
    );
    expect(docA.servers.map((s) => s.id).toSet(), {'srv-0', 'srv-a', 'srv-b'});

    // Machine B now runs syncNow() and receives the complete merged set too.
    await syncB.syncNow();
    expect(syncB.status, CatalogSyncStatus.success);
    expect(docB.servers.map((s) => s.id).toSet(), {'srv-0', 'srv-a', 'srv-b'});

    // Neither machine skips falsely; subsequent syncNow on both skips cleanly because fingerprints match.
    final prevPuts = server.putHistory.length;
    await syncA.syncNow();
    await syncB.syncNow();
    expect(syncA.lastOpSkipped, isTrue);
    expect(syncB.lastOpSkipped, isTrue);
    expect(server.putHistory.length, prevPuts);
  });

  test('412 retry exhaustion fails cleanly and never binds stale ETag to localHash', () async {
    final temp = await Directory.systemTemp.createTemp('webdav_412_exhaust_');
    addTearDown(() async => temp.delete(recursive: true));

    final server = await _FakeHttpWebDavServer.start();
    addTearDown(server.close);

    final cfg = WebDavConfig(
      enabled: true,
      serverUrl: server.baseUrl,
      username: 'u',
      password: 'p',
      remotePath: '/AgentHub',
      autoSync: false,
      autoPull: false,
      pollIntervalSeconds: 60,
      pushDebounceSeconds: 5,
    );
    final codec = CatalogZipCodec();
    final remoteZipPath = WebDavZipPaths.catalogZip(cfg);
    final initialBytes = await codec.encodeDocumentBytes(
      const CatalogSyncDocument(
        servers: [
          SyncableServer(
            id: 'srv-remote',
            name: 'Remote',
            transport: 'stdio',
            command: 'npx',
            updatedAt: 1000,
          ),
        ],
        updatedAt: 1000,
      ),
    );
    server.files[remoteZipPath] = _StoredRemoteFile(
      bytes: initialBytes,
      etag: '"etag-initial"',
      mTime: DateTime.now().toUtc(),
    );
    server.forceAlways412 = true;

    final stateStore = PackageSyncStateStore();
    var localDoc = const CatalogSyncDocument(
      servers: [
        SyncableServer(
          id: 'srv-local',
          name: 'Local',
          transport: 'stdio',
          command: 'node',
          updatedAt: 2000,
        ),
      ],
      updatedAt: 2000,
    );
    final sync = WebDavSyncService(
      loadConfig: () async => cfg,
      loadLocalDocument: () async => localDoc,
      applyDocument: (d) async => localDoc = d,
      baseStore: CatalogSyncBaseStore(
        pathProvider: () => p.join(temp.path, 'base.json'),
      ),
      zipTransfer: WebDavZipTransfer(),
      syncStateStore: stateStore,
      catalogZip: codec,
    );
    addTearDown(sync.dispose);

    await sync.pushNow();
    expect(sync.status, CatalogSyncStatus.error);
    expect(server.putHistory.length, WebDavSyncService.maxConflictRetries + 1);
    expect(stateStore.get(PackageVersionStore.catalogKey), isNull);

    // Once server stops conflicting, next push succeeds (never falsely skipped).
    server.forceAlways412 = false;
    await sync.pushNow();
    expect(sync.status, CatalogSyncStatus.success);
    expect(sync.lastOpSkipped, isFalse);
    expect(
      stateStore.get(PackageVersionStore.catalogKey)?.remoteFingerprint,
      isNotNull,
    );
  });

  test('weak ETag server triggers SHA-256 readback check and catches concurrent overwrite', () async {
    final temp = await Directory.systemTemp.createTemp('webdav_weak_readback_');
    addTearDown(() async => temp.delete(recursive: true));

    final server = await _FakeHttpWebDavServer.start()..weakEtags = true;
    addTearDown(server.close);

    final cfg = WebDavConfig(
      enabled: true,
      serverUrl: server.baseUrl,
      username: 'u',
      password: 'p',
      remotePath: '/AgentHub',
      autoSync: false,
      autoPull: false,
      pollIntervalSeconds: 60,
      pushDebounceSeconds: 5,
    );
    final codec = CatalogZipCodec();
    final remoteZipPath = WebDavZipPaths.catalogZip(cfg);

    const sB = SyncableServer(
      id: 'srv-b',
      name: 'B',
      transport: 'stdio',
      command: 'npx',
      updatedAt: 1500,
    );
    server.files[remoteZipPath] = _StoredRemoteFile(
      bytes: await codec.encodeDocumentBytes(
        const CatalogSyncDocument(servers: [sB], updatedAt: 1500),
      ),
      etag: server.nextEtag(),
      mTime: DateTime.now().toUtc(),
    );

    // Simulate Machine B overwriting immediately after Machine A's first weak-ETag PUT,
    // by swapping the stored bytes on the first GET readback after PUT.
    var overwriteOnce = true;
    const sC = SyncableServer(
      id: 'srv-c',
      name: 'C',
      transport: 'stdio',
      command: 'uvx',
      updatedAt: 1800,
    );
    final cDocBytes = await codec.encodeDocumentBytes(
      const CatalogSyncDocument(servers: [sB, sC], updatedAt: 1800),
    );
    server.onBeforePut = (srv, path, req) async {
      // Nothing before PUT; we intercept after 1st PUT by checking putHistory below.
    };

    var localDoc = const CatalogSyncDocument(
      servers: [
        SyncableServer(
          id: 'srv-a',
          name: 'A',
          transport: 'stdio',
          command: 'node',
          updatedAt: 2000,
        ),
      ],
      updatedAt: 2000,
    );

    final stateStore = PackageSyncStateStore();
    // Wrap WebDavZipTransfer to simulate another machine overwriting on remote right after A's first PUT.
    final transfer = _OverwriteOnFirstReadbackTransfer(
      server: server,
      remoteZipPath: remoteZipPath,
      injectOverwriteOnce: () {
        if (!overwriteOnce) return false;
        overwriteOnce = false;
        server.files[remoteZipPath] = _StoredRemoteFile(
          bytes: cDocBytes,
          etag: server.nextEtag(),
          mTime: DateTime.now().toUtc(),
        );
        return true;
      },
    );

    final sync = WebDavSyncService(
      loadConfig: () async => cfg,
      loadLocalDocument: () async => localDoc,
      applyDocument: (d) async => localDoc = d,
      baseStore: CatalogSyncBaseStore(
        pathProvider: () => p.join(temp.path, 'base.json'),
      ),
      zipTransfer: transfer,
      syncStateStore: stateStore,
      catalogZip: codec,
    );
    addTearDown(sync.dispose);

    await sync.pushNow();
    expect(sync.status, CatalogSyncStatus.success);
    // Weak ETag omitted If-Match, readback caught overwrite, re-merged {srv-a, srv-b, srv-c}, and re-uploaded!
    expect(server.putHistory.every((r) => r.ifMatch == null), isTrue);
    expect(localDoc.servers.map((s) => s.id).toSet(), {'srv-a', 'srv-b', 'srv-c'});
    final remoteFinal = codec.decodeBytes(server.files[remoteZipPath]!.bytes);
    expect(
      remoteFinal.servers.map((s) => s.id).toSet(),
      {'srv-a', 'srv-b', 'srv-c'},
    );
  });

  test('HubController background poll vs concurrent local addServer race never wipes local additions', () async {
    final temp = await Directory.systemTemp.createTemp('hub_poll_add_race_');
    addTearDown(() async => temp.delete(recursive: true));

    const cfg = WebDavConfig(
      enabled: true,
      serverUrl: 'https://dav.example.com/',
      username: 'u',
      password: 'p',
      remotePath: '/AgentHub',
      autoSync: false,
      autoPull: false,
      pollIntervalSeconds: 60,
      pushDebounceSeconds: 5,
    );

    final codec = CatalogZipCodec();
    final remoteZip = File(p.join(temp.path, 'remote_catalog.zip'));
    await codec.writeDocument(
      doc: const CatalogSyncDocument(
        servers: [
          SyncableServer(
            id: 'srv-remote',
            name: 'Remote',
            transport: 'stdio',
            command: 'npx',
            updatedAt: 1000,
          ),
        ],
        updatedAt: 1000,
      ),
      zipPath: remoteZip.path,
    );

    final downloadStarted = Completer<void>();
    final releaseDownload = Completer<void>();
    final transfer = _GatedCatalogTransfer(
      downloadStarted: downloadStarted,
      releaseDownload: releaseDownload,
    );
    transfer.remoteFiles[WebDavZipPaths.catalogZip(cfg)] =
        await remoteZip.readAsBytes();

    final catalogStore = _MemoryCatalogStore();
    final hub = McpPaths.withProfile(
      temp,
      () => HubController(
        catalogStore: catalogStore,
        webDavConfigStore: _MemoryWebDavConfigStore(cfg),
        operationLogStore: OperationLogStore(persistToFile: false),
        zipTransfer: transfer,
        syncBaseStore: CatalogSyncBaseStore(
          pathProvider: () => p.join(temp.path, 'sync_base.json'),
        ),
        initiallyLoading: false,
      ),
    );
    hub.webDavConfig = cfg;
    addTearDown(() async {
      await hub.shutdown();
      hub.dispose();
    });

    await McpPaths.withProfile(temp, () async {
      // 1. Start background poll merge (pauses while downloading remote catalog).
      final pollFuture = hub.webDavSync.mergeNow(automatic: true);
      await downloadStarted.future;

      // 2. While download is in flight, user adds a new local server.
      final versionBeforeAdd = hub.catalogMutationVersion;
      await hub.addServer(
        name: 'local-concurrent',
        transport: McpTransport.stdio,
        command: 'node',
        enabled: false,
        cloneRepo: false,
      );
      expect(hub.catalogMutationVersion, greaterThan(versionBeforeAdd));

      // 3. Release remote download; HubController must re-merge against fresh local servers!
      releaseDownload.complete();
      await pollFuture;

      final ids = hub.servers.map((s) => s.id).toSet();
      expect(ids, containsAll(['srv-remote', 'local-concurrent']));

      // Remote also receives the merged document containing both servers.
      final uploaded = codec.decodeBytes(
        transfer.remoteFiles[WebDavZipPaths.catalogZip(cfg)]!,
      );
      expect(
        uploaded.servers.map((s) => s.id).toSet(),
        containsAll(['srv-remote', 'local-concurrent']),
      );
    });
  });

  test('HubController background poll vs concurrent local removeServer race never resurrects deleted server', () async {
    final temp = await Directory.systemTemp.createTemp('hub_poll_remove_race_');
    addTearDown(() async => temp.delete(recursive: true));

    const cfg = WebDavConfig(
      enabled: true,
      serverUrl: 'https://dav.example.com/',
      username: 'u',
      password: 'p',
      remotePath: '/AgentHub',
      autoSync: false,
      autoPull: false,
      pollIntervalSeconds: 60,
      pushDebounceSeconds: 5,
    );

    const sharedSrv = SyncableServer(
      id: 'srv-shared',
      name: 'Shared',
      transport: 'stdio',
      command: 'npx',
      updatedAt: 1000,
    );
    const remoteAddedSrv = SyncableServer(
      id: 'srv-remote-added',
      name: 'Remote Added',
      transport: 'stdio',
      command: 'uvx',
      updatedAt: 2000,
    );

    final codec = CatalogZipCodec();
    final remoteZip = File(p.join(temp.path, 'remote_catalog.zip'));
    await codec.writeDocument(
      doc: const CatalogSyncDocument(
        servers: [sharedSrv, remoteAddedSrv],
        updatedAt: 2000,
      ),
      zipPath: remoteZip.path,
    );

    final baseStore = CatalogSyncBaseStore(
      pathProvider: () => p.join(temp.path, 'sync_base.json'),
    );
    await baseStore.save(
      const CatalogSyncDocument(servers: [sharedSrv], updatedAt: 1000),
    );

    final downloadStarted = Completer<void>();
    final releaseDownload = Completer<void>();
    final transfer = _GatedCatalogTransfer(
      downloadStarted: downloadStarted,
      releaseDownload: releaseDownload,
    );
    transfer.remoteFiles[WebDavZipPaths.catalogZip(cfg)] =
        await remoteZip.readAsBytes();

    final catalogStore = _MemoryCatalogStore()
      ..stored = [
        const McpServerEntry(
          id: 'srv-shared',
          name: 'Shared',
          transport: McpTransport.stdio,
          command: 'npx',
          enabled: false,
          updatedAt: 1000,
        ),
      ];
    final hub = McpPaths.withProfile(
      temp,
      () => HubController(
        catalogStore: catalogStore,
        webDavConfigStore: _MemoryWebDavConfigStore(cfg),
        operationLogStore: OperationLogStore(persistToFile: false),
        zipTransfer: transfer,
        syncBaseStore: baseStore,
        initiallyLoading: false,
      ),
    );
    hub.webDavConfig = cfg;
    addTearDown(() async {
      await hub.shutdown();
      hub.dispose();
    });

    await McpPaths.withProfile(temp, () async {
      await hub.load();
      expect(hub.serverById('srv-shared'), isNotNull);

      final pollFuture = hub.webDavSync.mergeNow(automatic: true);
      await downloadStarted.future;

      // User deletes 'srv-shared' locally while background poll is downloading remote.
      await hub.removeServer('srv-shared');
      expect(hub.serverById('srv-shared'), isNull);

      releaseDownload.complete();
      await pollFuture;

      expect(hub.serverById('srv-shared'), isNull);
      expect(hub.serverById('srv-remote-added'), isNotNull);

      final uploaded = codec.decodeBytes(
        transfer.remoteFiles[WebDavZipPaths.catalogZip(cfg)]!,
      );
      expect(uploaded.servers.map((s) => s.id), ['srv-remote-added']);
      expect(uploaded.tombstones.containsKey('srv-shared'), isTrue);
    });
  });

  test('HubController.addServer checks duplicate ID before clone and load() refreshes rotated hubMCP token headers', () async {
    final temp = await Directory.systemTemp.createTemp('hub_dup_and_load_');
    addTearDown(() async {
      McpPaths.resetOpenCodePathCache();
      if (await temp.exists()) {
        await temp.delete(recursive: true);
      }
    });

    await McpPaths.withProfile(temp, () async {
      McpPaths.resetOpenCodePathCache();
      // Pre-seed Cursor mcp.json with an outdated hubMCP Bearer token.
      await McpClientConfigurator.configure(
        AgentPlatformId.cursor,
        servers: const [
          McpServerEntry(
            id: HubMcpConstants.serverKey,
            name: 'Agent Hub',
            transport: McpTransport.http,
            url: 'http://127.0.0.1:18766/mcp',
            enabled: true,
            builtIn: true,
          ),
        ],
        extraHeadersByServerId: const {
          HubMcpConstants.serverKey: {'Authorization': 'Bearer stale-old-token'},
        },
      );

      final repoService = _CountingCloneRepoService();
      final hub = HubController(
        catalogStore: _MemoryCatalogStore(),
        repoService: repoService,
        webDavConfigStore: _MemoryWebDavConfigStore(WebDavConfig.empty),
        operationLogStore: OperationLogStore(persistToFile: false),
        syncBaseStore: CatalogSyncBaseStore(
          pathProvider: () => p.join(temp.path, 'sync_base.json'),
        ),
      );
      addTearDown(() async {
        await hub.shutdown();
        hub.dispose();
      });

      await hub.load();
      expect(hub.hubMcpHost.isRunning, isTrue);
      final token = hub.hubMcpHost.authToken;
      expect(token, isNotNull);
      expect(token, isNot('stale-old-token'));

      // Cursor config was refreshed with the rotated Bearer token during load()!
      final cursorPath = AgentPlatforms.of(AgentPlatformId.cursor).mcpConfig!.configFilePath()!;
      final cursorText = await File(cursorPath).readAsString();
      expect(cursorText, contains('Bearer $token'));
      expect(cursorText, isNot(contains('stale-old-token')));
      expect(hub.cursorAlignReport?.isAligned, isTrue);

      // Duplicate ID check must reject BEFORE calling McpRepoService.clone.
      await hub.addServer(
        name: 'my-mcp',
        transport: McpTransport.stdio,
        command: 'node',
        enabled: false,
        cloneRepo: false,
      );
      expect(repoService.cloneCalls, 0);

      await expectLater(
        hub.addServer(
          name: 'my-mcp',
          transport: McpTransport.stdio,
          repoUrl: 'https://github.com/example/my-mcp.git',
          command: 'node',
          enabled: false,
          cloneRepo: true,
        ),
        throwsStateError,
      );
      expect(repoService.cloneCalls, 0);

      await expectLater(
        hub.addServer(
          name: HubMcpConstants.serverKey,
          transport: McpTransport.http,
          repoUrl: 'https://github.com/example/hubMCP.git',
          url: 'http://127.0.0.1:9999/mcp',
          enabled: false,
          cloneRepo: true,
        ),
        throwsStateError,
      );
      expect(repoService.cloneCalls, 0);
    });
  });
}

class _OverwriteOnFirstReadbackTransfer extends WebDavZipTransfer {
  _OverwriteOnFirstReadbackTransfer({
    required this.server,
    required this.remoteZipPath,
    required this.injectOverwriteOnce,
  });

  final _FakeHttpWebDavServer server;
  final String remoteZipPath;
  final bool Function() injectOverwriteOnce;
  bool _sawFirstPut = false;

  @override
  Future<void> uploadBytes({
    required wd.Client client,
    required Uint8List bytes,
    required String remotePath,
  }) async {
    await super.uploadBytes(
      client: client,
      bytes: bytes,
      remotePath: remotePath,
    );
    if (remotePath == remoteZipPath && !_sawFirstPut) {
      _sawFirstPut = true;
      injectOverwriteOnce();
    }
  }
}

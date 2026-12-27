import 'package:flutter_test/flutter_test.dart';
import 'package:mcp_hub/webdav/catalog_merge.dart';
import 'package:mcp_hub/webdav/catalog_sync_document.dart';

SyncableServer server(String id, {int updatedAt = 1, String? name}) {
  return SyncableServer(
    id: id,
    name: name ?? id,
    transport: 'stdio',
    updatedAt: updatedAt,
    command: 'npx',
  );
}

void main() {
  test('remote-only addition is kept', () {
    final base = CatalogSyncDocument(servers: [server('a')], updatedAt: 1);
    final local = base;
    final remote = CatalogSyncDocument(
      servers: [server('a'), server('b', updatedAt: 2)],
      updatedAt: 2,
    );
    final merged = CatalogMerge.merge(local: local, remote: remote, base: base);
    expect(merged.servers.map((s) => s.id), ['a', 'b']);
  });

  test('local-only addition is kept', () {
    final base = CatalogSyncDocument(servers: [server('a')], updatedAt: 1);
    final remote = base;
    final local = CatalogSyncDocument(
      servers: [server('a'), server('c', updatedAt: 3)],
      updatedAt: 3,
    );
    final merged = CatalogMerge.merge(local: local, remote: remote, base: base);
    expect(merged.servers.map((s) => s.id), ['a', 'c']);
  });

  test('same id conflict prefers newer updatedAt', () {
    final base = CatalogSyncDocument(
      servers: [server('a', name: 'old', updatedAt: 1)],
      updatedAt: 1,
    );
    final local = CatalogSyncDocument(
      servers: [server('a', name: 'local', updatedAt: 5)],
      updatedAt: 5,
    );
    final remote = CatalogSyncDocument(
      servers: [server('a', name: 'remote', updatedAt: 4)],
      updatedAt: 4,
    );
    final merged = CatalogMerge.merge(local: local, remote: remote, base: base);
    expect(merged.servers.single.name, 'local');
  });

  test('tombstone deletes when newer than entry', () {
    final base = CatalogSyncDocument(
      servers: [server('a', updatedAt: 1)],
      updatedAt: 1,
    );
    final local = CatalogSyncDocument(
      servers: const [],
      updatedAt: 3,
      tombstones: const {'a': 3},
    );
    final remote = CatalogSyncDocument(
      servers: [server('a', updatedAt: 1)],
      updatedAt: 1,
    );
    final merged = CatalogMerge.merge(local: local, remote: remote, base: base);
    expect(merged.servers, isEmpty);
    expect(merged.tombstones['a'], 3);
  });

  test('tombstones merge with per-key max across base, local, and remote', () {
    final base = CatalogSyncDocument(
      servers: [server('live', updatedAt: 1)],
      updatedAt: 100,
      tombstones: const {'t1': 300, 't2': 100},
    );
    final local = CatalogSyncDocument(
      servers: [server('live', updatedAt: 1), server('loc', updatedAt: 200)],
      updatedAt: 200,
      tombstones: const {'t1': 150, 't2': 500, 't3': 250},
    );
    final remote = CatalogSyncDocument(
      servers: [server('live', updatedAt: 1), server('rem', updatedAt: 220)],
      updatedAt: 220,
      tombstones: const {'t1': 200, 't2': 400, 't3': 600},
    );

    final merged = CatalogMerge.merge(local: local, remote: remote, base: base);
    expect(merged.tombstones['t1'], 300);
    expect(merged.tombstones['t2'], 500);
    expect(merged.tombstones['t3'], 600);
  });

  test('clock skew never resurrects deletion when surviving copy matches base', () {
    // Base & remote have server('a') with updatedAt = 10000 (remote clock ahead).
    // Local deleted 'a' with skewed backward clock tombAt = 500 < 10000.
    final base = CatalogSyncDocument(
      servers: [server('a', updatedAt: 10000)],
      updatedAt: 10000,
    );
    final local = CatalogSyncDocument(
      servers: const [],
      updatedAt: 500,
      tombstones: const {'a': 500},
    );
    final remote = CatalogSyncDocument(
      servers: [server('a', updatedAt: 10000)],
      updatedAt: 10000,
    );

    final mergedLocalDel = CatalogMerge.merge(
      local: local,
      remote: remote,
      base: base,
    );
    expect(mergedLocalDel.servers, isEmpty);
    expect(mergedLocalDel.tombstones['a'], 500);

    // Symmetric: remote deleted 'a' with skewed clock, local unchanged from base.
    final mergedRemoteDel = CatalogMerge.merge(
      local: remote,
      remote: local,
      base: base,
    );
    expect(mergedRemoteDel.servers, isEmpty);
    expect(mergedRemoteDel.tombstones['a'], 500);
  });

  test('modified copy after base survives older tombstone when content changed', () {
    final base = CatalogSyncDocument(
      servers: [server('a', name: 'v1', updatedAt: 1000)],
      updatedAt: 1000,
    );
    final local = CatalogSyncDocument(
      servers: const [],
      updatedAt: 1200,
      tombstones: const {'a': 1200},
    );
    final remote = CatalogSyncDocument(
      servers: [server('a', name: 'v2-edited', updatedAt: 1500)],
      updatedAt: 1500,
    );

    final merged = CatalogMerge.merge(local: local, remote: remote, base: base);
    expect(merged.servers.map((s) => s.name), ['v2-edited']);
    expect(merged.tombstones.containsKey('a'), isFalse);
  });

  test('tombstone GC prunes entries older than 90-day TTL and enforces max cap', () {
    const dayMs = 24 * 60 * 60 * 1000;
    const now = 1800000000000;
    final base = CatalogSyncDocument(servers: [server('keep', updatedAt: 1)], updatedAt: 1);
    final local = CatalogSyncDocument(
      servers: [server('keep', updatedAt: 1), server('loc', updatedAt: 2)],
      updatedAt: 2,
      tombstones: {
        'expired': now - 91 * dayMs,
        'fresh-1': now - 10 * dayMs,
        'fresh-2': now - 5 * dayMs,
      },
    );
    final remote = CatalogSyncDocument(
      servers: [server('keep', updatedAt: 1), server('rem', updatedAt: 3)],
      updatedAt: 3,
      tombstones: {
        'fresh-3': now - 1 * dayMs,
        'fresh-4': now - 2 * dayMs,
      },
    );

    final ttlPruned = CatalogMerge.merge(
      local: local,
      remote: remote,
      base: base,
      nowMs: now,
    );
    expect(ttlPruned.tombstones.containsKey('expired'), isFalse);
    expect(
      ttlPruned.tombstones.keys.toSet(),
      {'fresh-1', 'fresh-2', 'fresh-3', 'fresh-4'},
    );

    final capped = CatalogMerge.merge(
      local: local,
      remote: remote,
      base: base,
      nowMs: now,
      maxTombstones: 2,
    );
    expect(capped.tombstones.keys.toSet(), {'fresh-3', 'fresh-4'});
  });

  test('tombstone GC also prunes on equal-doc fast path', () {
    const dayMs = 24 * 60 * 60 * 1000;
    const now = 1800000000000;
    final doc = CatalogSyncDocument(
      servers: [server('a', updatedAt: now)],
      updatedAt: now,
      tombstones: {
        'old': now - 95 * dayMs,
        'recent': now - 2 * dayMs,
      },
    );

    final merged = CatalogMerge.merge(
      local: doc,
      remote: doc,
      base: doc,
      nowMs: now,
    );
    expect(merged.tombstones.keys.toSet(), {'recent'});
  });
}

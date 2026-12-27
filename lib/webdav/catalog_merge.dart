import 'catalog_sync_document.dart';

/// Entry-level three-way merge for MCP catalog sync.
abstract final class CatalogMerge {
  static const int defaultTombstoneTtlMs = 90 * 24 * 60 * 60 * 1000;
  static const int defaultMaxTombstones = 2000;
  static const int _minEpochMsForDefaultGc = 1000000000000;

  static CatalogSyncDocument merge({
    required CatalogSyncDocument local,
    required CatalogSyncDocument remote,
    required CatalogSyncDocument base,
    int? nowMs,
    int tombstoneTtlMs = defaultTombstoneTtlMs,
    int maxTombstones = defaultMaxTombstones,
  }) {
    if (_docsEqual(local, remote)) {
      return _applyTombstoneGc(
        local,
        nowMs: nowMs,
        tombstoneTtlMs: tombstoneTtlMs,
        maxTombstones: maxTombstones,
      );
    }
    if (_docsEqual(remote, base)) {
      return _applyTombstoneGc(
        local,
        nowMs: nowMs,
        tombstoneTtlMs: tombstoneTtlMs,
        maxTombstones: maxTombstones,
      );
    }
    if (_docsEqual(local, base)) {
      return _applyTombstoneGc(
        remote,
        nowMs: nowMs,
        tombstoneTtlMs: tombstoneTtlMs,
        maxTombstones: maxTombstones,
      );
    }

    final localMap = {for (final s in local.servers) s.id: s};
    final remoteMap = {for (final s in remote.servers) s.id: s};
    final baseMap = {for (final s in base.servers) s.id: s};

    final tombstones = <String, int>{};
    void mergeTombstones(Map<String, int> source) {
      for (final entry in source.entries) {
        final prev = tombstones[entry.key];
        if (prev == null || entry.value > prev) {
          tombstones[entry.key] = entry.value;
        }
      }
    }

    mergeTombstones(base.tombstones);
    mergeTombstones(local.tombstones);
    mergeTombstones(remote.tombstones);

    final ids = <String>{
      ...localMap.keys,
      ...remoteMap.keys,
      ...baseMap.keys,
    };

    final merged = <SyncableServer>[];
    for (final id in ids) {
      final l = localMap[id];
      final r = remoteMap[id];
      final b = baseMap[id];
      final tombAt = tombstones[id] ?? 0;

      if (l == null && r == null) {
        continue;
      }

      // Deletion wins if tombstone is newer than surviving copy,
      // or if the other side has not modified the entry since base (clock-skew safe).
      if (l == null && r != null) {
        if (tombAt > r.updatedAt) continue;
        if (b != null && r.sameContent(b)) {
          continue;
        }
        merged.add(r);
        continue;
      }
      if (r == null && l != null) {
        if (tombAt > l.updatedAt) continue;
        if (b != null && l.sameContent(b)) {
          continue;
        }
        merged.add(l);
        continue;
      }

      // Both present.
      final left = l!;
      final right = r!;
      if (left.sameContent(right)) {
        merged.add(left.updatedAt >= right.updatedAt ? left : right);
        continue;
      }
      if (b != null && left.sameContent(b)) {
        merged.add(right);
        continue;
      }
      if (b != null && right.sameContent(b)) {
        merged.add(left);
        continue;
      }
      // Same-entry conflict: newer updatedAt wins; device-stable tie-break by id+name hash not needed.
      merged.add(left.updatedAt >= right.updatedAt ? left : right);
    }

    // Drop tombstones for live ids and apply TTL + max-count GC.
    final live = {for (final s in merged) s.id};
    tombstones.removeWhere((id, _) => live.contains(id));
    _pruneTombstonesInPlace(
      tombstones,
      nowMs: nowMs,
      tombstoneTtlMs: tombstoneTtlMs,
      maxTombstones: maxTombstones,
    );

    final updatedAt = [
      local.updatedAt,
      remote.updatedAt,
      ...merged.map((s) => s.updatedAt),
    ].fold<int>(0, (a, b) => a > b ? a : b);

    merged.sort((a, b) => a.id.compareTo(b.id));
    return CatalogSyncDocument(
      servers: merged,
      updatedAt: updatedAt,
      tombstones: tombstones,
    );
  }

  static CatalogSyncDocument _applyTombstoneGc(
    CatalogSyncDocument doc, {
    int? nowMs,
    int tombstoneTtlMs = defaultTombstoneTtlMs,
    int maxTombstones = defaultMaxTombstones,
  }) {
    if (doc.tombstones.isEmpty) return doc;
    final live = {for (final s in doc.servers) s.id};
    final pruned = Map<String, int>.from(doc.tombstones)
      ..removeWhere((id, _) => live.contains(id));
    _pruneTombstonesInPlace(
      pruned,
      nowMs: nowMs,
      tombstoneTtlMs: tombstoneTtlMs,
      maxTombstones: maxTombstones,
    );
    if (pruned.length == doc.tombstones.length &&
        pruned.entries.every((e) => doc.tombstones[e.key] == e.value)) {
      return doc;
    }
    return doc.copyWith(tombstones: pruned);
  }

  static void _pruneTombstonesInPlace(
    Map<String, int> tombstones, {
    int? nowMs,
    int tombstoneTtlMs = defaultTombstoneTtlMs,
    int maxTombstones = defaultMaxTombstones,
  }) {
    if (tombstones.isEmpty) return;
    if (tombstoneTtlMs > 0) {
      if (nowMs != null) {
        tombstones.removeWhere((_, ts) => nowMs - ts > tombstoneTtlMs);
      } else {
        final effectiveNow = DateTime.now().millisecondsSinceEpoch;
        tombstones.removeWhere(
          (_, ts) =>
              ts >= _minEpochMsForDefaultGc &&
              effectiveNow - ts > tombstoneTtlMs,
        );
      }
    }
    if (maxTombstones >= 0 && tombstones.length > maxTombstones) {
      final entries = tombstones.entries.toList()
        ..sort((a, b) {
          final byTime = a.value.compareTo(b.value);
          return byTime != 0 ? byTime : a.key.compareTo(b.key);
        });
      final excess = entries.length - maxTombstones;
      for (var i = 0; i < excess; i++) {
        tombstones.remove(entries[i].key);
      }
    }
  }

  static bool _docsEqual(CatalogSyncDocument a, CatalogSyncDocument b) {
    if (a.servers.length != b.servers.length) return false;
    if (a.tombstones.length != b.tombstones.length) return false;
    final am = {for (final s in a.servers) s.id: s};
    for (final s in b.servers) {
      final other = am[s.id];
      if (other == null || !other.sameContent(s)) return false;
    }
    for (final e in a.tombstones.entries) {
      if (b.tombstones[e.key] != e.value) return false;
    }
    return true;
  }
}

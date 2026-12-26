import 'dart:async';

import 'package:flutter/material.dart';

/// Reloads Antigravity item counts on first frame and when the app resumes
/// (with a cooldown to prevent redundant I/O storms).
class CursorCountRefreshScope extends StatefulWidget {
  const CursorCountRefreshScope({
    super.key,
    required this.refresh,
    required this.child,
    this.cooldown = const Duration(seconds: 15),
  });

  final Future<void> Function() refresh;
  final Widget child;
  final Duration cooldown;

  @override
  State<CursorCountRefreshScope> createState() =>
      _CursorCountRefreshScopeState();
}

class _CursorCountRefreshScopeState extends State<CursorCountRefreshScope>
    with WidgetsBindingObserver {
  var _refreshing = false;
  DateTime? _lastRefreshAt;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_refresh(force: true));
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(_refresh(force: false));
    }
  }

  Future<void> _refresh({required bool force}) async {
    if (_refreshing) return;
    final last = _lastRefreshAt;
    if (!force &&
        last != null &&
        DateTime.now().difference(last) < widget.cooldown) {
      return;
    }
    _refreshing = true;
    _lastRefreshAt = DateTime.now();
    try {
      await widget.refresh();
    } finally {
      _refreshing = false;
    }
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

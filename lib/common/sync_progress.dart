import 'dart:async';

import 'package:flutter/foundation.dart';

import 'app_locale.dart';

/// 同步操作被用户主动取消时抛出的异常。
class SyncCancelledException implements Exception {
  SyncCancelledException([String? message])
    : message = message ?? tr('已取消同步', 'Sync cancelled');

  final String message;

  @override
  String toString() => message;
}

/// 协作式同步取消令牌，支持监听器通知与 Zone 级联传播。
class SyncCancellationToken extends ChangeNotifier {
  static final Object _zoneKey = Object();

  static SyncCancellationToken? get current {
    final raw = Zone.current[_zoneKey];
    return raw is SyncCancellationToken ? raw : null;
  }

  static Future<T> runWith<T>(
    SyncCancellationToken token,
    Future<T> Function() action,
  ) => runZoned(action, zoneValues: {_zoneKey: token});

  bool _isCancelled = false;

  bool get isCancelled => _isCancelled;

  void cancel() {
    if (_isCancelled) return;
    _isCancelled = true;
    notifyListeners();
  }

  void throwIfCancelled() {
    if (_isCancelled) {
      throw SyncCancelledException();
    }
  }
}

/// 一次下载/上传的进度快照。
class SyncProgress {
  const SyncProgress({
    required this.label,
    this.current = 0,
    this.total,
    this.cancellationToken,
  });

  /// 例如「正在下载 Skill」。
  final String label;
  final int current;

  /// 未知总数时为 null，进度条走不确定态。
  final int? total;

  /// 可选的取消令牌，供 UI 取消条触发协作式中断。
  final SyncCancellationToken? cancellationToken;

  double? get value {
    final max = total;
    if (max == null || max <= 0) return null;
    return (current / max).clamp(0.0, 1.0);
  }

  String get caption {
    final max = total;
    if (max != null && max > 0) return '$label  $current / $max';
    if (current > 0) {
      return tr('$label  已处理 $current 项', '$label  $current processed');
    }
    return label;
  }
}

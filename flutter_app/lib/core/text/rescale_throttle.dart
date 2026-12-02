// file: lib/core/text/rescale_throttle.dart

import 'text_scale_key.dart';

enum ThrottleVerdict {
  /// 立刻重排
  applyNow,

  /// 等窗口结束再来一次（合并中间态）
  defer,

  /// 完全忽略（变化太小 / 与当前生效值相同）
  drop,
}

class RescaleThrottle {
  RescaleThrottle({this.windowMs = 120, this.minRelativeChange = 0.02});

  /// 节流窗口，单位 ms；<=0 表示不节流
  final int windowMs;

  /// 相对变化阈值，低于它直接 drop
  final double minRelativeChange;

  TextScaleKey? _appliedKey; // 当前生效 key
  TextScaleKey? _pendingKey; // defer 期间被合并的最新 key
  int? _lastApplyMs; // 上次真正 apply 的时刻（ms）

  int _applyCount = 0;
  int _deferCount = 0;
  int _dropCount = 0;

  int get applyCount => _applyCount;

  int get deferCount => _deferCount;

  int get dropCount => _dropCount;

  /// 字号变化请求。返回本次该怎么处理。
  ThrottleVerdict onScaleChanged(TextScaleKey next, {required int nowMs}) {
    final TextScaleKey? applied = _appliedKey;

    // 1) 与当前生效 key 等价 -> drop
    if (applied != null && applied.sameAs(next)) {
      _dropCount++;
      return ThrottleVerdict.drop;
    }

    // 2) 变化太小（<minRelativeChange）-> drop
    if (applied != null &&
        !next.changedEnoughFrom(applied, threshold: minRelativeChange)) {
      _dropCount++;
      return ThrottleVerdict.drop;
    }

    // 3) 距上次 apply 不足 windowMs -> defer，并记住最新 key
    final int? last = _lastApplyMs;
    if (windowMs > 0 && last != null) {
      final int elapsed = nowMs - last;
      if (elapsed >= 0 && elapsed < windowMs) {
        _pendingKey = next;
        _deferCount++;
        return ThrottleVerdict.defer;
      }
      // elapsed < 0（时间回拨）：不按 defer 处理，直接放行并重置窗口起点，
      // 否则窗口永远等不到，节流会被锁死。
    }

    // 4) applyNow（重置窗口起点）
    _applyNow(next, nowMs);
    return ThrottleVerdict.applyNow;
  }

  /// 窗口到期时调用：若期间有被 defer 的变化，返回该应用的最新 key，否则 null
  TextScaleKey? onWindowElapsed({required int nowMs}) {
    final TextScaleKey? pending = _pendingKey;
    if (pending == null) {
      return null; // 无待应用项：返回 null 且不改状态
    }
    final int? last = _lastApplyMs;
    if (windowMs > 0 && last != null) {
      final int elapsed = nowMs - last;
      // 未到期（且不是回拨）就什么都不做；回拨时放行，避免死锁
      if (elapsed >= 0 && elapsed < windowMs) {
        return null;
      }
    }
    _applyNow(pending, nowMs);
    return pending;
  }

  void _applyNow(TextScaleKey key, int nowMs) {
    _appliedKey = key;
    _pendingKey = null;
    // 时间回拨时也把起点重置为 nowMs：后续 nowMs-lastApplyMs 才算得出非负间隔
    _lastApplyMs = nowMs;
    _applyCount++;
  }
}

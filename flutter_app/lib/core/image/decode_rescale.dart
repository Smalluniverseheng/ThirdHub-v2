// file: lib/core/image/decode_rescale.dart

import 'dart:math' as math;

/// 解码目标尺寸（像素）。恒为偶数、恒 >= 2、恒 <= maxEdge。
class DecodeTarget {
  const DecodeTarget({
    required this.width,
    required this.height,
    required this.dprKey,
  });

  final int width;
  final int height;

  /// dpr 的规范化字符串（两位小数），参与缓存键。
  final String dprKey;

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is DecodeTarget &&
        other.width == width &&
        other.height == height &&
        other.dprKey == dprKey;
  }

  @override
  int get hashCode => Object.hash(width, height, dprKey);

  @override
  String toString() => 'DecodeTarget(${width}x$height, dpr=$dprKey)';
}

/// 一次"这张图要多大"的请求。
class RescaleRequest {
  const RescaleRequest({
    required this.key,
    required this.logicalWidth,
    required this.logicalHeight,
    required this.devicePixelRatio,
    this.fullscreen = false,
  });

  /// 图片唯一键（不含尺寸）。
  final String key;

  /// 逻辑宽（dp）。
  final double logicalWidth;

  /// 逻辑高（dp）。
  final double logicalHeight;

  final double devicePixelRatio;

  /// 全屏查看器：抬约束盒。
  final bool fullscreen;

  @override
  String toString() => 'RescaleRequest($key, ${logicalWidth}x$logicalHeight, '
      'dpr=$devicePixelRatio, fullscreen=$fullscreen)';
}

/// 决策结果。
class RescaleDecision {
  const RescaleDecision({
    required this.key,
    required this.action,
    required this.target,
    required this.reason,
    required this.cancelInflight,
    required this.cacheKey,
  });

  final String key;

  /// 'reuse' | 'decode' | 'upgrade' | 'downgrade'
  final String action;

  final DecodeTarget target;

  /// 机器可读的短横线短语。
  final String reason;

  /// 变大时必须 true。
  final bool cancelInflight;

  /// 'img:<key>@WxH'
  final String cacheKey;

  @override
  String toString() => 'RescaleDecision($key, $action, $target, $reason, '
      'cancelInflight=$cancelInflight, $cacheKey)';
}

/// 跨屏 DPI / 窗口尺寸变化下的解码尺寸重算器。
///
/// `targetFor` 是纯尺寸推导（只依赖入参，不看已记忆的状态）；
/// `decide` 额外维护"每个 key 上次采纳的 target"，用**相对变化量**判断是否重解。
///
/// 注意：因为需要持有状态（上次尺寸表 + 降级计数），本类无法提供 `const`
/// 构造；请在页面/服务层持有一个长生命周期实例复用，不要每次调用都 new 一个，
/// 否则"上次尺寸"会丢失、`decide` 每次都按 first-time 返回 decode。
class DecodeRescaler {
  DecodeRescaler({
    this.maxEdge = 2048,
    this.minChangeRatio = 0.15,
    this.floorEdge = 2,
    this.maxTracked = 512,
  });

  /// 长边上限（px）。
  final int maxEdge;

  /// 相对变化超过它才重解。
  final double minChangeRatio;

  /// 尺寸下限（绝不 0）。
  final int floorEdge;

  /// 记住多少个 key 的上次尺寸。
  final int maxTracked;

  /// dpr 合法区间下界。低于它按它处理并计降级。
  static const double _minDpr = 0.5;

  /// dpr 合法区间上界。高于它按它处理并计降级。
  static const double _maxDpr = 4.0;

  /// 像素值封顶，避免 1e300 这类脏输入走到 int 溢出分支。
  static const double _pixelCap = 10000000.0;

  /// 插入序即 LRU 序：命中时先 remove 再 put，淘汰时取第一个。
  final Map<String, DecodeTarget> _lastTargets = <String, DecodeTarget>{};

  int _degradedCount = 0;

  /// 因脏入参被降级处理的次数（dpr 非法 / 越界、逻辑尺寸非正等），给诊断用。
  int get degradedCount => _degradedCount;

  /// 当前跟踪的 key 数。
  int get trackedCount => _lastTargets.length;

  /// 有效下限：保证 >= 2 且为偶数（否则"恒为偶数、恒 >= 2"的契约会被破坏）。
  int get _floor {
    if (floorEdge < 2) return 2;
    return floorEdge.isEven ? floorEdge : floorEdge + 1;
  }

  /// 有效跟踪容量：<= 0 按 1。
  int get _trackCapacity => maxTracked <= 0 ? 1 : maxTracked;

  /// 纯函数：只由入参决定尺寸，不看内部状态（仅降级计数会累加）。
  DecodeTarget targetFor(RescaleRequest req) {
    // 1. dpr 净化
    final double dpr = _sanitizeDpr(req.devicePixelRatio);

    // 5. 约束盒（先定 limit，后面收缩才有一致的上限）
    final int limit = _limitFor(req.fullscreen);

    // 2/3/4. 逻辑尺寸净化 -> 乘 dpr 上取整 -> 取偶向下
    int w = _floorGuard(_toEvenDown(_toPixel(req.logicalWidth, dpr)));
    int h = _floorGuard(_toEvenDown(_toPixel(req.logicalHeight, dpr)));

    // 7. 等比收缩（不放大），两维共用同一个 k
    final int longEdge = math.max(w, h);
    if (longEdge > limit) {
      final double k = limit / longEdge;
      w = _floorGuard(_toEvenDown(_shrink(w, k)));
      h = _floorGuard(_toEvenDown(_shrink(h, k)));
    }

    // 8. dprKey 规范化
    return DecodeTarget(
      width: w,
      height: h,
      dprKey: dpr.toStringAsFixed(2),
    );
  }

  /// 有状态：记住每个 key 上次采纳的 target，决定 reuse / decode / upgrade / downgrade。
  RescaleDecision decide(RescaleRequest req) {
    final DecodeTarget target = targetFor(req);
    final String cacheKey = cacheKeyFor(req.key, target);

    // 先摘出旧记录：命中即算一次使用，稍后重新插入到 LRU 尾部。
    final DecodeTarget? previous = _lastTargets.remove(req.key);

    if (previous == null) {
      _remember(req.key, target);
      return RescaleDecision(
        key: req.key,
        action: 'decode',
        target: target,
        reason: 'first-time',
        cancelInflight: false,
        cacheKey: cacheKey,
      );
    }

    final double change = _relativeChange(previous, target);

    // 阈值边界：change 恰好等于 minChangeRatio 时按 reuse（判据 <=，即重解要求 >）
    if (change <= minChangeRatio) {
      // 关键：reuse 也要覆盖记录。尺寸慢慢漂移时必须跟上，否则越漂越远、
      // 最后一次性跳变（那一下会走 upgrade 并且取消在途）。
      _remember(req.key, target);
      return RescaleDecision(
        key: req.key,
        action: 'reuse',
        target: target,
        reason: 'within-threshold',
        cancelInflight: false,
        cacheKey: cacheKey,
      );
    }

    final bool grew =
        target.width * target.height > previous.width * previous.height;
    _remember(req.key, target);
    return RescaleDecision(
      key: req.key,
      action: grew ? 'upgrade' : 'downgrade',
      target: target,
      // 变大才抢在途：旧的小图已经解出来也没意义了。
      reason: grew ? 'grew' : 'shrank',
      cancelInflight: grew,
      cacheKey: cacheKey,
    );
  }

  /// 缓存键：`img:<key>@<W>x<H>`。
  String cacheKeyFor(String key, DecodeTarget target) =>
      'img:$key@${target.width}x${target.height}';

  // ---------------------------------------------------------------------------
  // 尺寸链内部步骤
  // ---------------------------------------------------------------------------

  double _sanitizeDpr(double raw) {
    if (!raw.isFinite || raw <= 0) {
      _degradedCount++;
      return 1.0;
    }
    if (raw < _minDpr) {
      _degradedCount++;
      return _minDpr;
    }
    if (raw > _maxDpr) {
      _degradedCount++;
      return _maxDpr;
    }
    return raw;
  }

  /// 逻辑尺寸 -> 像素：非有限或非正按 0 参与运算（最终由下限兜底，绝不产出 0）。
  int _toPixel(double logical, double dpr) {
    if (!logical.isFinite || logical <= 0) {
      _degradedCount++;
      return 0;
    }
    final double raw = math.min(logical * dpr, _pixelCap);
    // 用 ceil：少一像素就糊；round 会把 399.2 变成 399。
    return raw.ceil();
  }

  /// 取偶向下：YUV 4:2:0 / 硬件解码器要求按 2 对齐补边。
  int _toEvenDown(int px) {
    if (px <= 0) return 0;
    return px - (px % 2);
  }

  /// 只对像素值做四舍五入，比例 k 由调用方统一给出。
  int _shrink(int px, double k) {
    if (px <= 0) return 0;
    return (px * k).round();
  }

  int _floorGuard(int px) => px < _floor ? _floor : px;

  /// 全屏抬约束盒，非全屏按 maxEdge 的一半（列表缩略图不需要 2048）。
  int _limitFor(bool fullscreen) {
    final int raw = fullscreen ? maxEdge : maxEdge ~/ 2;
    return raw < _floor ? _floor : raw;
  }

  double _relativeChange(DecodeTarget previous, DecodeTarget next) {
    double ratio(int before, int after) {
      if (before <= 0) return 0;
      return (after - before).abs() / before;
    }

    return math.max(
      ratio(previous.width, next.width),
      ratio(previous.height, next.height),
    );
  }

  void _remember(String key, DecodeTarget target) {
    _lastTargets.remove(key);
    _lastTargets[key] = target;
    while (_lastTargets.length > _trackCapacity) {
      // Map 保持插入序，第一个即最久未使用。
      _lastTargets.remove(_lastTargets.keys.first);
    }
  }
}

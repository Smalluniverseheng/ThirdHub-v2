// file: lib/core/image/fade_in_policy.dart
// dart:core 由 Dart 默认导入，无需显式写 import。
// 标准库没有「解码状态机」也没有 Timer 注入容器，这里用纯字段 + int Function() nowMs 替代；
// 类内不起 Timer，动画进度一律由调用方喂给 opacityAt(elapsedMs)，保证可精确单测。

/// 图片可见阶段：empty → placeholder → blur → decoded 只能单向前进；failed 为终态。
enum ImagePhase { empty, placeholder, blur, decoded, failed }

class FadeInPolicy {
  final int fadeMs;
  final int minShowPlaceholderMs;
  final bool fadeWhenFromCache;

  /// 外部注入的时钟（毫秒）。不在这里起 Timer，也不读 DateTime.now()。
  final int Function() nowMs;

  ImagePhase _phase = ImagePhase.empty;
  bool _fromCache = false;
  int? _placeholderShownAtMs;
  int? _decodedAtMs;

  FadeInPolicy({
    this.fadeMs = 180,
    this.minShowPlaceholderMs = 0,
    this.fadeWhenFromCache = false,
    required this.nowMs,
  });

  ImagePhase get phase => _phase;

  /// empty → placeholder。decoded / blur / failed 之后一律忽略（列表复用乱序）。
  void onPlaceholderShown() {
    if (_phase != ImagePhase.empty) return;
    _phase = ImagePhase.placeholder;
    _placeholderShownAtMs = nowMs();
  }

  /// empty 或 placeholder → blur。已 blur / decoded / failed 时忽略。
  void onBlurReady() {
    if (_phase != ImagePhase.empty && _phase != ImagePhase.placeholder) return;
    _phase = ImagePhase.blur;
  }

  /// 前进到 decoded；failed 终态与重复 decoded 事件都忽略，不回退 phase。
  void onDecoded({required bool fromCache}) {
    if (_phase == ImagePhase.failed || _phase == ImagePhase.decoded) return;
    _phase = ImagePhase.decoded;
    _fromCache = fromCache;
    _decodedAtMs = nowMs();
  }

  /// 任意非终态 → failed；failed 之后再来的任何事件都被各方法开头的判断吞掉。
  void onFailed() {
    if (_phase == ImagePhase.failed) return;
    _phase = ImagePhase.failed;
  }

  /// 返回 0..1 的透明度。分段边界采用闭区间：
  ///   elapsedMs ∈ (-INF, 0]        → 0.0（含 0）
  ///   elapsedMs ∈ (0, fadeMs)      → elapsedMs / fadeMs（两端开区间）
  ///   elapsedMs ∈ [fadeMs, +INF)   → 1.0（含 fadeMs）
  ///
  /// 缓存命中且 fadeWhenFromCache == false 时直接短路为 1.0，与 elapsedMs 无关。
  /// 非 decoded 阶段（含 failed）返回 0.0：真图还没到位，不应提前可见。
  double opacityAt(int elapsedMs) {
    if (_phase != ImagePhase.decoded) return 0.0;
    if (_fromCache && !fadeWhenFromCache) return 1.0;
    if (elapsedMs >= fadeMs) return 1.0;
    if (elapsedMs <= 0) return 0.0;
    return elapsedMs / fadeMs;
  }

  /// decoded 且淡入已到 1.0，或 failed → true；其余 false。
  /// 淡入起点取 onDecoded 时注入的时钟读数，而不是「开始解码」的时刻。
  bool get isSettled {
    if (_phase == ImagePhase.failed) return true;
    if (_phase != ImagePhase.decoded) return false;
    final int start = _decodedAtMs ?? nowMs();
    return opacityAt(nowMs() - start) >= 1.0;
  }

  /// 占位块「还要等多少毫秒」才能撤掉，不是「总共展示多久」。
  /// remain ∈ (0, +INF) 返回等待量；remain ∈ (-INF, 0] 返回 0（含 0）。
  /// 未展示过占位块时返回 0，避免 null 参与减法。
  int placeholderMinHoldMs() {
    final int? start = _placeholderShownAtMs;
    if (start == null) return 0;
    final int remain = minShowPlaceholderMs - (nowMs() - start);
    return remain > 0 ? remain : 0;
  }
}

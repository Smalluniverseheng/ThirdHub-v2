// file: lib/core/scroll/fling_solver.dart

/// 分页滚动的 fling 求解器：纯 Dart，只依赖 dart:core。
///
/// 全局约定：
/// - 时间只取 [ScrollSample.tMs]（毫秒 int），不读系统时钟、不起定时器。
/// - 距离单位 px，速度单位 px/s；正方向 = 向内容深处。
/// - 标准库没有「带容差的相等比较」，这里用 `(a - b).abs() < 1e-9` 替代。
/// - 非法输入一律静默降级，不抛异常；降级点见各成员文档。

const double _kEps = 1e-9;

/// 速度采样窗口（毫秒）。窗口是闭区间：[lastT - windowMs, lastT]，等于边界的样本算进来。
const int _kDefaultWindowMs = 200;

/// 余量折算时间常数（秒）：额外页数 = floor((|v| - minFling) * 0.15 / pageExtent)。
/// 取 0.15 秒的理由：模拟抬手后约 150ms 的减速行程，使超出阈值的速度与额外页数线性相关。
const double _kExtraSeconds = 0.15;

/// 近似相等：误差 < 1e-9 视为相等（严格小于，上界开）。
/// NaN 参与运算结果仍为 NaN，`NaN < eps` 为 false，故 NaN 永不被判为相等。
bool approximatelyEqual(double a, double b) => (a - b).abs() < _kEps;

/// 一次采样：tMs 为样本自带时间戳（毫秒），pos 为滚动位置（px）。
/// 调用方应保证时间单调递增；越序样本由求解器容错丢弃。
class ScrollSample {
  final int tMs;
  final double pos;

  const ScrollSample(this.tMs, this.pos);
}

/// fling 求解结果。targetOffset 恒等于 targetIndex * pageExtent。
class FlingResult {
  final double velocity;
  final int targetIndex;
  final double targetOffset;

  const FlingResult(this.velocity, this.targetIndex, this.targetOffset);
}

/// 静默降级预处理：
/// - pos 为 NaN 或 ±Inf 的样本丢弃；
/// - 时间倒退的样本（tMs < 上一个有效样本的 tMs）丢弃，保留单调非递减序列；
/// - tMs 相等的样本保留（由首尾时间戳相等的除零保护处理）。
List<ScrollSample> _sanitized(List<ScrollSample> samples) {
  final result = <ScrollSample>[];
  for (final s in samples) {
    if (s.pos.isNaN || s.pos.isInfinite) continue;
    if (result.isNotEmpty && s.tMs < result.last.tMs) continue;
    result.add(s);
  }
  return result;
}

/// 把索引夹在 [0, count - 1] 闭区间内；count > 0 由调用方保证。
int _clampIndex(int value, int count) {
  if (value < 0) return 0;
  final int maxIndex = count - 1;
  if (value > maxIndex) return maxIndex;
  return value;
}

class FlingSolver {
  const FlingSolver._();

  /// 计算抬手速度（px/s，带方向）。
  ///
  /// 选「首尾差商」而非指数加权：窗口内首尾样本权重明确（各 1），可精确断言。
  /// 公式：v = (pos_last - pos_first) / (t_last - t_first) * 1000。
  ///
  /// 窗口为闭区间：tMs >= lastT - windowMs 的样本全部参与，恰好等于边界的样本算进来。
  /// windowMs <= 0 表示不裁剪（用全部有效样本）。
  ///
  /// 静默降级（均返回 0.0，不抛异常）：
  /// - 有效样本 < 2；窗口内样本 < 2；
  /// - 首尾时间戳相同（手停住）→ 除零保护；
  /// - 结果出现 NaN/Inf。
  static double velocityOf(List<ScrollSample> samples, {required int windowMs}) {
    final valid = _sanitized(samples);
    if (valid.length < 2) return 0.0;

    final int lastT = valid.last.tMs;
    final int startT = windowMs > 0 ? lastT - windowMs : valid.first.tMs;
    final inWindow = valid.where((s) => s.tMs >= startT).toList();
    if (inWindow.length < 2) return 0.0;

    final first = inWindow.first;
    final last = inWindow.last;
    final int dt = last.tMs - first.tMs;
    if (dt == 0) return 0.0;

    final double v = (last.pos - first.pos) * 1000.0 / dt;
    if (v.isNaN || v.isInfinite) return 0.0;
    return v;
  }

  /// 只松手（无 fling）时的最近页吸附。
  ///
  /// 四舍五入：.5 远离 0 进位（Dart `double.round()` 的既有契约，2.5→3、-2.5→-3）。
  /// 结果夹在 [0, pageCount - 1] 闭区间。
  ///
  /// 静默降级：pageExtent <= 0、pageCount <= 0、position 为 NaN/Inf → 返回 0。
  static int nearestIndex(double position, double pageExtent, int pageCount) {
    if (pageExtent <= 0 || pageCount <= 0 || position.isNaN || position.isInfinite) return 0;
    final double raw = position / pageExtent;
    return _clampIndex(raw.round(), pageCount);
  }

  /// 求解 fling 吸附目标。
  ///
  /// 1) v = velocityOf(...)，默认窗口 [_kDefaultWindowMs] 毫秒，闭区间。
  /// 2) 低速分界：|v| < minFlingVelocity 用严格小于（上界开）；
  ///    误差 < 1e-9 视为相等时按高速（>=）处理。低速走 [nearestIndex] 最近页。
  /// 3) 高速方向优先：anchor = floor(position / pageExtent)，
  ///    正向 target = anchor + 1 + extra，负向 target = anchor - 1 - extra；
  ///    extra = floor((|v| - minFling) * 0.15 / pageExtent)，阈值处 extra = 0。
  ///    用 floor 而非 ceil：位置恰在 index*pageExtent 边界时（闭区间，边界归右侧页下界）
  ///    floor 仍得 index，±1 一定能走出当前页——这就是 >= 与 > 的区别。
  /// 4) 目标页夹在 [0, pageCount - 1] 闭区间，越界拉回边界页。
  /// 5) targetOffset 恒等于 targetIndex * pageExtent。
  ///
  /// 静默降级：几何非法（pageExtent <= 0/NaN/Inf、pageCount <= 0）、
  /// currentPosition 或 minFlingVelocity 为 NaN/Inf → 返回 FlingResult(0, 0, 0)。
  /// minFlingVelocity < 0 按 0 处理。速度本身的降级见 [velocityOf]。
  static FlingResult settle({
    required List<ScrollSample> samples,
    required double pageExtent,
    required int pageCount,
    required double currentPosition,
    required double minFlingVelocity,
    int windowMs = _kDefaultWindowMs,
  }) {
    if (pageExtent <= 0 || pageExtent.isNaN || pageExtent.isInfinite ||
        pageCount <= 0 || currentPosition.isNaN || currentPosition.isInfinite ||
        minFlingVelocity.isNaN || minFlingVelocity.isInfinite) {
      return const FlingResult(0.0, 0, 0.0);
    }
    final double minFling = minFlingVelocity < 0 ? 0.0 : minFlingVelocity;

    double v = velocityOf(samples, windowMs: windowMs);
    if (v.isNaN || v.isInfinite) v = 0.0;

    final int target;
    final bool lowSpeed = approximatelyEqual(v, 0.0) || v.abs() < minFling - _kEps;
    if (lowSpeed) {
      target = nearestIndex(currentPosition, pageExtent, pageCount);
    } else {
      final double rawPage = currentPosition / pageExtent;
      final int anchor = rawPage.floor();
      final double excess = v.abs() - minFling;
      final int extra = excess <= _kEps ? 0 : (excess * _kExtraSeconds / pageExtent).floor();
      final int rawTarget = v > 0.0 ? anchor + 1 + extra : anchor - 1 - extra;
      target = _clampIndex(rawTarget, pageCount);
    }

    return FlingResult(v, target, target * pageExtent);
  }
}

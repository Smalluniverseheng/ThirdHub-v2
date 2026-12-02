// file: lib/core/video/thumb_strip.dart
import 'dart:math' as math;

/// 条带布局的静态参数。
class StripSpec {
  const StripSpec({
    required this.durationMs,
    required this.stripWidth,
    required this.thumbWidth,
    this.gap = 2.0,
    this.intervalMs = 10000,
    this.overscan = 2,
  });

  /// 媒体总时长，单位 ms。
  final int durationMs;

  /// 条带可视宽度（逻辑像素），由外部布局给出。
  final double stripWidth;

  /// 单张缩略图宽度。
  final double thumbWidth;

  /// 相邻缩略图之间的间隙，允许为负（缩放后重叠），实际按 0 处理。
  final double gap;

  /// 采样间隔，即每隔多久一张缩略图。
  final int intervalMs;

  /// 可见区间左右各多备几张。
  final int overscan;

  /// 有效采样间隔：`intervalMs <= 0` 视作 1000，防除零。
  int get effectiveIntervalMs => intervalMs <= 0 ? 1000 : intervalMs;

  /// 有效缩略图宽度：`thumbWidth <= 0`（含 NaN）按 1.0 处理，防 `stride == 0`。
  double get effectiveThumbWidth => thumbWidth > 0 ? thumbWidth : 1.0;

  /// 有效间隙：`gap < 0`（含 NaN）夹到 0。
  double get effectiveGap => gap > 0 ? gap : 0.0;

  /// 总张数：**向上取整**，末段不足一个 interval 也要有一张，且至少 1 张。
  int get count {
    if (durationMs <= 0) return 1;
    final interval = effectiveIntervalMs;
    final raw = (durationMs + interval - 1) ~/ interval;
    return math.max(1, raw);
  }

  /// 单张占位宽度（含 gap）。
  double get stride => effectiveThumbWidth + effectiveGap;

  /// 全部张数排下来的总宽（末张不带 gap）。
  double get contentWidth {
    final n = count;
    if (n <= 0) return effectiveThumbWidth;
    return n * effectiveThumbWidth + (n - 1) * effectiveGap;
  }
}

/// 一次布局求解的结果。
class StripLayout {
  const StripLayout({
    required this.firstIndex,
    required this.lastIndex,
    required this.xByIndex,
    required this.playheadIndex,
    required this.playheadX,
    required this.clamped,
  });

  /// 渲染区间左端，闭。
  final int firstIndex;

  /// 渲染区间右端，**开**：渲染时用 `for (i = first; i < last; i++)`。
  final int lastIndex;

  /// 只含可见区间内的项，key = index，value = 该项左上角 x。
  final Map<int, double> xByIndex;

  /// 播放头所在格索引。
  final int playheadIndex;

  /// 播放头绘制位置的 x（离散格左边界，不是按 ms 比例换算）。
  final double playheadX;

  /// 播放头是否被夹过（入参越界）。
  final bool clamped;

  /// 渲染区间长度。
  int get length => lastIndex - firstIndex;
}

/// 纯逻辑的缩略图条带布局求解器：不依赖 Flutter，不读时钟。
class ThumbStrip {
  ThumbStrip(this.spec);

  final StripSpec spec;

  /// 索引 -> 该项左上角 x。越界索引**夹到 [0, count-1]**，不抛。
  double xOf(int index) {
    final n = spec.count;
    final i = _clampInt(index, 0, n - 1);
    return i * spec.stride;
  }

  /// 索引 -> 该项代表的时间点（ms）：`index * intervalMs`，夹到 `durationMs`。
  int timeOf(int index) {
    final n = spec.count;
    final i = _clampInt(index, 0, n - 1);
    final t = i * spec.effectiveIntervalMs;
    final d = spec.durationMs;
    if (t < 0) return 0;
    if (d > 0 && t > d) return d;
    return t;
  }

  /// 时间 -> 索引：**floor** 到所在格；负数夹 0，超时长夹 count-1。
  int indexOfTime(int timeMs) {
    final n = spec.count;
    if (timeMs <= 0) return 0;
    if (timeMs >= spec.durationMs) return n - 1;
    final i = timeMs ~/ spec.effectiveIntervalMs;
    return _clampInt(i, 0, n - 1);
  }

  /// 拖动位置 -> 索引：先夹 x 到 [0, contentWidth]，再 `floor(x / stride)`，再夹。
  /// NaN / Infinity 一律当 0 处理（用 `!(x > 0)` 判断，`num.clamp` 会透传 NaN）。
  int indexAtX(double x) {
    final n = spec.count;
    if (!(x > 0)) return 0;
    if (x >= spec.contentWidth) return n - 1;
    final stride = spec.stride;
    if (!(stride > 0)) return 0;
    return _clampInt((x / stride).floor(), 0, n - 1);
  }

  /// 主入口：给定播放头位置（ms）与当前可见窗口（条带的逻辑左/右边界 x），
  /// 返回需要渲染的区间与坐标。`overscan` 左右各扩，再夹到 [0, count]。
  StripLayout layout({
    required int playheadMs,
    required double visibleLeft,
    required double visibleRight,
  }) {
    final n = spec.count;
    final stride = spec.stride;

    var first = _clampInt(_floorToInt(visibleLeft / stride) - spec.overscan, 0, n);
    var last = _clampInt(_ceilToInt(visibleRight / stride) + spec.overscan, 0, n);

    // 脏入参或极端窗口：至少渲染 1 张，右端仍然是开区间端点。
    if (last <= first) {
      last = _clampInt(first + 1, 0, n);
      if (last <= first) {
        first = _clampInt(last - 1, 0, n - 1);
      }
    }

    final xByIndex = <int, double>{};
    for (var i = first; i < last; i++) {
      xByIndex[i] = i * stride;
    }

    final playheadIndex = indexOfTime(playheadMs);
    final playheadX = playheadIndex * stride;
    final clamped = playheadMs < 0 || playheadMs > spec.durationMs;

    return StripLayout(
      firstIndex: first,
      lastIndex: last,
      xByIndex: xByIndex,
      playheadIndex: playheadIndex,
      playheadX: playheadX,
      clamped: clamped,
    );
  }

  /// 吸附：把 x 吸附到最近缩略图的**中心**。返回吸附后的 x（夹在条带内）。
  double snapX(double x) {
    final n = spec.count;
    final half = spec.effectiveThumbWidth / 2;
    if (n <= 1) return half;

    final target = indexAtX(x) * spec.stride + half;
    final lo = half;
    final hi = spec.contentWidth - half;
    if (hi <= lo) return lo;
    if (!(target > lo)) return lo;
    if (target > hi) return hi;
    return target;
  }
}

/// 把 double 安全地 floor 成 int：NaN 当 0，超大值先夹再转，避免 `toInt` 抛错。
int _floorToInt(double v) {
  if (v.isNaN) return 0;
  final f = v.floorToDouble();
  if (f >= 1073741824.0) return 1073741824;
  if (f <= -1073741824.0) return -1073741824;
  return f.toInt();
}

/// 把 double 安全地 ceil 成 int：NaN 当 0，超大值先夹再转，避免 `toInt` 抛错。
int _ceilToInt(double v) {
  if (v.isNaN) return 0;
  final c = v.ceilToDouble();
  if (c >= 1073741824.0) return 1073741824;
  if (c <= -1073741824.0) return -1073741824;
  return c.toInt();
}

/// int 版夹取（不用 `num.clamp`，避免返回 num 造成类型推断问题）。
int _clampInt(int value, int lower, int upper) {
  if (upper < lower) return lower;
  if (value < lower) return lower;
  if (value > upper) return upper;
  return value;
}

// file: lib/core/video/strip_sampler.dart
//
// 进度预览条带取样：给定时长 / 间隔 / 列数，算出"该请求哪几张、先请求哪张"。
// 纯 Dart：只 import 'dart:core' 与 'dart:math'，不碰 Flutter，可脱离播放器单测。
//
// 时间一律用毫秒 int（durationMs / positionMs），不用 Duration。
// 帧覆盖的时间区间为**左闭右开** [startMs, startMs + intervalMs)；
// 条带窗口与拖动计划里的**索引区间一律是闭区间** [firstIndex, lastIndex]。
import 'dart:math' as math;

/// 条带取样规格。
class StripSpec {
  /// 视频总时长（毫秒）。坏元数据可能 <= 0，[frameCount] 会兜底成 1 张。
  /// durationMs 本身是"左闭右开"的上端，但 [indexAt] 对它取末张，保证不越界。
  final int durationMs;

  /// 单张缩略图代表的时间跨度（毫秒），要求 > 0；<= 0 时内部退化成 1ms，避免除零。
  final int intervalMs;

  /// 单张缩略图的显示宽度（px），只参与条带总宽换算，不参与取样。
  final int thumbWidthPx;

  /// 条带一屏显示多少列，要求 > 0；<= 0 时内部退化成 1。
  final int columnCount;

  const StripSpec({
    required this.durationMs,
    required this.intervalMs,
    required this.thumbWidthPx,
    required this.columnCount,
  });

  /// 防御性间隔：标准库没有"参数合法性"的运行时保证，这里用三元兜底除零。
  int get safeIntervalMs => intervalMs > 0 ? intervalMs : 1;

  /// 防御性列数：同上，避免窗口计算里出现 0 列或负列。
  int get safeColumnCount => columnCount > 0 ? columnCount : 1;

  /// 取样张数 = ceil(durationMs / intervalMs)，且至少 1 张。
  ///
  /// 用 ceil 而不是 floor：末段不满一个 interval 时它仍然是一格画面。
  /// duration=5000、interval=2000 → ceil(2.5)=3 张（0~2s / 2~4s / 4~5s）；
  /// 用 floor 只得 2 张，最后 1000ms 没有任何图可显示。
  /// 整除时不多出格子：duration=4000 → 4000/2000 = 2，闭区间上端 4000 不算新格子。
  int get frameCount {
    if (durationMs <= 0) return 1;
    // 标准库没有整数 ceil，这里用 (a + b - 1) ~/ b 实现。
    final int ceil = (durationMs + safeIntervalMs - 1) ~/ safeIntervalMs;
    return ceil < 1 ? 1 : ceil;
  }

  /// 末张索引，闭区间上端。
  int get lastIndex => frameCount - 1;

  /// 一屏条带的像素总宽 = 列数 * 单张宽度；雪碧图行高 = 总帧数 / 列数 向上取整，可直接算。
  int get stripWidthPx => thumbWidthPx * safeColumnCount;

  /// 时间点 → 帧索引。返回闭区间 [0, frameCount - 1] 内的整数。
  ///
  /// 语义：帧 i 覆盖**左闭右开**区间 [i*interval, (i+1)*interval)。
  /// 因此 positionMs 恰为 interval 整数倍时取**下一张**：20s / 2s = 10 → 取 10，不取 9。
  /// 取 9 会让画面比手指位置慢一格（第 9 张覆盖 18~20s，手指已经在 20s 的起点上）。
  ///
  /// 边界（全部闭区间钳制）：
  ///   positionMs < 0            → 0
  ///   positionMs >= durationMs  → frameCount - 1（末张，不越界）
  int indexAt(int positionMs) {
    if (positionMs <= 0) return 0;
    final int raw = positionMs ~/ safeIntervalMs; // 正数整除即向下取整；负数已在上面拦掉。
    return raw > lastIndex ? lastIndex : raw;
  }

  /// 该索引代表区间的**起点**（闭区间左端）= index * intervalMs。
  /// 末张可能不满一个 interval（duration=5000、index=2 → 起点 4000，实际覆盖 4000~5000）。
  int startMsOfIndex(int index) => index * safeIntervalMs;

  /// 雪碧图行号：row = index ~/ columnCount。
  int spriteRowOfIndex(int index) => index ~/ safeColumnCount;

  /// 雪碧图列号：col = index % columnCount（Dart 的 % 对正除数恒返回非负，index<0 也安全）。
  int spriteColOfIndex(int index) => index % safeColumnCount;
}

/// 一屏可见窗口 + 请求顺序。
class StripWindow {
  /// 窗口左端（闭区间），已钳制在 [0, frameCount - 1]。
  final int firstIndex;

  /// 窗口右端（闭区间），已钳制在 [firstIndex, frameCount - 1]。
  final int lastIndex;

  /// 手指所在帧。
  final int focusIndex;

  /// 请求顺序：focus 优先，向两侧交替扩散。元素唯一，且都落在 [firstIndex, lastIndex] 闭区间内。
  final List<int> order;

  const StripWindow({
    required this.firstIndex,
    required this.lastIndex,
    required this.focusIndex,
    required this.order,
  });

  /// 窗口内索引个数（闭区间计数）。
  int get length => lastIndex >= firstIndex ? lastIndex - firstIndex + 1 : 0;

  /// 索引是否落在闭区间 [firstIndex, lastIndex] 内。
  bool contains(int index) =>
      lastIndex >= firstIndex && index >= firstIndex && index <= lastIndex;

  /// 计算一屏窗口。契约（照做，勿改）：
  /// 1. focusIndex = spec.indexAt(positionMs)
  /// 2. firstIndex = clamp(focusIndex - columnCount ~/ 2 - overscan, 0, frameCount - 1)
  /// 3. lastIndex  = clamp(firstIndex + columnCount - 1 + overscan * 2, firstIndex, frameCount - 1)
  /// 4. order = 从 focusIndex 向两侧交替扩散，只保留落在闭区间 [firstIndex, lastIndex] 的索引
  ///
  /// overscan = 两侧各多预取几格（闭区间外扩）；不会跨过 [0, frameCount - 1]。
  static StripWindow windowFor({
    required StripSpec spec,
    required int positionMs,
    required int overscan,
  }) {
    final int lastIdx = spec.lastIndex;
    final int edge = overscan > 0 ? overscan : 0;
    final int columns = spec.safeColumnCount;

    final int focusIndex = spec.indexAt(positionMs);
    final int rawFirst = focusIndex - columns ~/ 2 - edge;
    final int firstIndex =
        rawFirst < 0 ? 0 : (rawFirst > lastIdx ? lastIdx : rawFirst);
    final int rawLast = firstIndex + columns - 1 + edge * 2;
    final int lastIndex =
        rawLast < firstIndex ? firstIndex : (rawLast > lastIdx ? lastIdx : rawLast);

    final List<int> order = expandFromFocus(focusIndex, firstIndex, lastIndex);
    return StripWindow(
      firstIndex: firstIndex,
      lastIndex: lastIndex,
      focusIndex: focusIndex,
      // 标准库没有只读 List 类型，这里用 List.unmodifiable 包一层，防止调用方改乱顺序。
      order: List<int>.unmodifiable(order),
    );
  }

  /// 拖动过程的取样计划（手指从 fromMs 划到 toMs）。
  ///
  /// 精确规则（与用例一一对应）：
  /// 1. 候选集 = 闭区间 [min(indexAt(fromMs), indexAt(toMs)), max(...)] 内的**全部**索引；
  ///    起点与终点之外的索引不属于本次拖动，不请求（所以题目示例里的 16 不在候选内）。
  /// 2. 按 |index - indexAt(toMs)| **升序**排序；同距离时**索引大的在前**
  ///    （手指通常是往前拖，前向那一格更可能马上要用）。
  /// 3. 取前 maxRequests 个；maxRequests <= 0 返回空表。
  /// 4. fromMs == toMs 时返回单元素 [indexAt(toMs)]（没有拖动跨度可扩散）。
  /// 5. 候选集是连续区间，排序键 (距离, -index) 对每个索引唯一 → 结果天然去重且幂等。
  ///
  /// 为什么带起点没用：手指划过的距离已经把起点甩开，请求它只会占满解码槽，
  /// 把"松手要看的那张"挤到队尾——这正是"越拖越卡、松手没图"的直接原因。
  static List<int> planForDrag({
    required StripSpec spec,
    required int fromMs,
    required int toMs,
    required int maxRequests,
    required int overscan,
  }) {
    // overscan 对"拖动计划"不生效：它只决定窗口预取宽度。
    // 保留该参数是为了与 windowFor 接口对称，调用方可传同一份 UI 配置。
    if (maxRequests <= 0) return const <int>[];
    final int toIndex = spec.indexAt(toMs);
    if (fromMs == toMs) return <int>[toIndex];

    final int fromIndex = spec.indexAt(fromMs);
    final int lo = math.min(fromIndex, toIndex);
    final int hi = math.max(fromIndex, toIndex);

    final List<int> candidates = <int>[];
    for (int i = lo; i <= hi; i++) {
      candidates.add(i);
    }
    candidates.sort((int a, int b) {
      final int da = (a - toIndex).abs();
      final int db = (b - toIndex).abs();
      if (da != db) return da.compareTo(db);
      return b.compareTo(a); // 同距离：索引大的在前
    });

    final int take = math.min(maxRequests, candidates.length);
    return candidates.sublist(0, take);
  }
}

/// 从 focus 向两侧交替扩散：[focus, focus-1, focus+1, focus-2, focus+2, ...]。
///
/// 为什么必须这个顺序：拖动时只有手指下面那张是刚需，两侧只是预取。
/// 顺序反了（例如按 first→last 升序请求）就等于"松手后还在等第一张"，用户只看到白格。
List<int> expandFromFocus(int focusIndex, int firstIndex, int lastIndex) {
  final List<int> out = <int>[];
  if (lastIndex < firstIndex) return out;
  if (focusIndex < firstIndex || focusIndex > lastIndex) {
    // 契约外兜底：focus 不在窗口内时退化为升序，保证不丢不重。
    for (int i = firstIndex; i <= lastIndex; i++) {
      out.add(i);
    }
    return out;
  }
  out.add(focusIndex);
  int d = 1;
  while (focusIndex - d >= firstIndex || focusIndex + d <= lastIndex) {
    final int left = focusIndex - d;
    if (left >= firstIndex) out.add(left);
    final int right = focusIndex + d;
    if (right <= lastIndex) out.add(right);
    d++;
  }
  return out;
}

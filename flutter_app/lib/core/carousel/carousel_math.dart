// file: lib/core/carousel/carousel_math.dart

/// 一次求解结果。
class CarouselStep {
  const CarouselStep({
    required this.logicalIndex, // 当前逻辑页 [0, itemCount)
    required this.targetSlot, // 给定方向后的目标物理槽位
    required this.targetLogical, // 目标逻辑页
    required this.prefetch, // 应预取的逻辑页，升序、去重、最多 2 个
    required this.wrapCount, // 本次移动跨过的回绕次数（0 或 1）
  });
  final int logicalIndex;
  final int targetSlot;
  final int targetLogical;
  final List<int> prefetch;
  final int wrapCount;
}

class CarouselSolver {
  const CarouselSolver({
    required this.itemCount,
    this.peek = 0.0, // 左右各露出的宽度（逻辑像素）；0 = 不 peek
    this.autoPlayForward = true, // 自动播放方向
  });
  final int itemCount;
  final double peek;
  final bool autoPlayForward;

  /// 物理槽位（任意整数，可为负）→ 逻辑页 [0, itemCount)。
  /// 负数取模必须落正：slot = -1, itemCount = 7 → 6。
  int logicalOf(int slot) {
    if (itemCount <= 0) return -1;
    return slot % itemCount; // Dart 的 % 对 int 恒返回非负
  }

  /// 逻辑页 → 归一化物理槽位（与 logicalOf 在逻辑域互逆）。
  int slotOf(int logical) {
    if (itemCount <= 0) return -1;
    return logicalOf(logical);
  }

  /// 手势/程序翻页：从 fromSlot 出发按 delta（有符号页数）移动。
  /// delta == 0 → targetSlot == fromSlot、prefetch 只含相邻一个。
  CarouselStep step(int fromSlot, int delta) {
    if (itemCount <= 0) {
      return CarouselStep(
        logicalIndex: -1,
        targetSlot: fromSlot,
        targetLogical: -1,
        prefetch: const [],
        wrapCount: 0,
      );
    }

    final int logicalIndex = logicalOf(fromSlot);
    final int targetSlot = fromSlot + delta;
    final int targetLogical = logicalOf(targetSlot);

    // 规则 5：仅当目标页与起点页不同且跨过了 0/itemCount 边界时为 1。
    // 判别式：在同方向移动 |delta| 格后逻辑页发生了"折返"（绝对位移超过两端距离）。
    int wrapCount = 0;
    if (targetLogical != logicalIndex && delta != 0) {
      if (delta > 0) {
        if (logicalIndex + delta >= itemCount) wrapCount = 1;
      } else {
        if (logicalIndex + delta < 0) wrapCount = 1;
      }
    }

    final List<int> prefetch = _prefetch(targetLogical, delta);

    return CarouselStep(
      logicalIndex: logicalIndex,
      targetSlot: targetSlot,
      targetLogical: targetLogical,
      prefetch: prefetch,
      wrapCount: wrapCount,
    );
  }

  /// 自动播放的一步：等价 step(slotOf(current), autoPlayForward ? 1 : -1)。
  CarouselStep autoStep(int currentLogical) {
    return step(slotOf(currentLogical), autoPlayForward ? 1 : -1);
  }

  /// peek 状态下的当前页判定：给定手势位移 px（相对某页中心），
  /// |dx| <= 1/4 页宽 → 仍是本页；否则取更近的邻页。
  /// 页宽由调用方给（本类不知道视口），这是显式参数而不是隐式状态。
  int logicalAtDrag(int currentLogical, double dxPx, double pageWidth) {
    if (itemCount <= 0) return -1;
    // 规则 6/7：pageWidth 非正或非有限、dxPx 为 NaN/Infinity → 恒返回 currentLogical。
    if (!pageWidth.isFinite || pageWidth <= 0) return currentLogical;
    if (!dxPx.isFinite) return currentLogical;
    // 规则 6：阈值为页宽的 1/4，闭区间不翻页；peek 不参与判定。
    final double threshold = pageWidth / 4;
    final double adx = dxPx.abs();
    if (adx <= threshold) return currentLogical;
    // 越过阈值：正位移 → 下一页，负位移 → 上一页（回绕由 logicalOf 保证）。
    final int dir = dxPx > 0 ? 1 : -1;
    return logicalOf(currentLogical + dir);
  }

  /// 预取集合（升序、去重、最多 2 个）。
  List<int> _prefetch(int targetLogical, int delta) {
    if (itemCount <= 1) return const [];
    final int absDelta = delta.abs();
    final Set<int> set = <int>{};
    if (absDelta > 1) {
      // 规则 4：|delta| > 1 时只含目标页。
      set.add(targetLogical);
    } else {
      // delta == ±1：目标页 + 再往同方向一页；delta == 0：目标页 + 相邻一页。
      set.add(targetLogical);
      final int dir = delta >= 0 ? 1 : -1;
      set.add(logicalOf(slotOf(targetLogical) + dir));
    }
    final List<int> list = set.toList()..sort();
    return List<int>.unmodifiable(list);
  }
}

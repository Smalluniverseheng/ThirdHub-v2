// file: lib/core/layout/sticky_header.dart

/// TH-038 分组吸顶头位置求解器（纯 Dart，可脱离渲染树单测）。
///
/// 只依赖隐式导入的 dart:core；不引入渲染层依赖与平台尺寸类型。
/// 标准库没有 Rect，这里用 groupOffsets / headerExtent 这些 double 表达区间，
/// 并用 StickyHeaderState 这个自建值对象承载结果。

/// 分组描述。index 从 0 开始；itemCount <= 0 视为空组。
class HeaderGroup {
  const HeaderGroup({
    required this.index,
    required this.itemCount,
    required this.headerExtent,
  });

  final int index;
  final int itemCount;
  final double headerExtent;
}

/// 求解结果。pushingGroupIndex == null 表示当前没有推挤者。
class StickyHeaderState {
  const StickyHeaderState({
    required this.activeGroupIndex,
    required this.pinnedOffset,
    required this.pushingGroupIndex,
    required this.pushingAmount,
  });

  final int activeGroupIndex;
  final double pinnedOffset;
  final int? pushingGroupIndex;
  final double pushingAmount;
}

/// 纯函数求解器，无计时器、无系统时间读取，同一输入恒得同一输出。
class StickyHeaderSolver {
  const StickyHeaderSolver._();

  /// 逐组累加内容偏移；组间距恒为 0。
  ///
  /// 边界：返回列表第 i 项是组 i 头部的起始偏移，左端闭区间属于本组；
  /// 组 i 的内容区间 [offsets[i], offsets[i] + headerExtent + count*itemExtent) 右端开区间。
  /// 空组（itemCount <= 0）不占头高、不占偏移：筛选后不会在底部堆空白。
  static List<double> buildOffsets({
    required List<HeaderGroup> groups,
    required double headerExtentOf(HeaderGroup group),
    required double itemExtent,
    required double paddingTop,
  }) {
    final offsets = <double>[];
    var cursor = paddingTop;
    for (final group in groups) {
      offsets.add(cursor);
      if (group.itemCount <= 0) {
        continue;
      }
      // int * double 的静态类型不够直观，显式 toDouble() 保证全程 double 运算。
      cursor += headerExtentOf(group) + group.itemCount.toDouble() * itemExtent;
    }
    return offsets;
  }

  /// 按 scrollOffset 求当前吸顶组与被推挤量。
  /// viewportExtent 只用于兜底：负值视口走兜底，不参与推挤距离计算。
  static StickyHeaderState solve({
    required List<double> groupOffsets,
    required List<HeaderGroup> groups,
    required double scrollOffset,
    required double viewportExtent,
  }) {
    final firstNonEmpty = _firstNonEmpty(groups);
    final fallbackIndex = firstNonEmpty < 0 ? 0 : firstNonEmpty;

    StickyHeaderState idle(int index) {
      return StickyHeaderState(
        activeGroupIndex: index,
        pinnedOffset: 0.0,
        pushingGroupIndex: null,
        pushingAmount: 0.0,
      );
    }

    // 规则 3：scrollOffset <= 0（含过度滚动）单独兜底，左端闭区间。
    if (scrollOffset <= 0.0 ||
        viewportExtent < 0.0 ||
        firstNonEmpty < 0 ||
        groupOffsets.isEmpty) {
      return idle(fallbackIndex);
    }

    final n = groupOffsets.length < groups.length
        ? groupOffsets.length
        : groups.length;

    // 规则 1：偏移 <= scrollOffset 的最后一个非空组，左端闭区间、取等号。
    var active = -1;
    for (var i = 0; i < n; i++) {
      if (groups[i].itemCount > 0 && groupOffsets[i] <= scrollOffset) {
        active = i;
      }
    }
    if (active < 0) {
      // paddingTop > 0 且尚未滚到首组：没有任何组满足条件，走兜底。
      return idle(fallbackIndex);
    }

    // 下一非空组：空组不占头高，不能当推挤者；无非空组跳过时它等价于 active + 1。
    var next = active + 1;
    while (next < n && groups[next].itemCount <= 0) {
      next++;
    }
    if (next >= n) {
      return idle(active);
    }

    final headerExtent = groups[active].headerExtent;
    final nextOffset = groupOffsets[next];

    // 规则 2：推挤区间 (scrollOffset, scrollOffset + headerExtent]，左端开、右端闭。
    // 右端取等号 => pinnedOffset == 0（刚好贴上）；左端开 => 已接管则不再推挤。
    if (nextOffset <= scrollOffset || nextOffset > scrollOffset + headerExtent) {
      return idle(active);
    }

    final pinnedOffset = nextOffset - (scrollOffset + headerExtent);

    // 推挤量 = 头高 - (nextOffset - scrollOffset)，再夹到 [0, 头高]（两端均闭）。
    // 题面括注“即 nextOffset - scrollOffset”与 scrollOffset=100 时期望 0 冲突；
    // 按用例取补值（物理推挤距离），夹紧以防浮点误差把值顶成负数或超过头高。
    var pushingAmount = headerExtent - (nextOffset - scrollOffset);
    if (pushingAmount < 0.0) {
      pushingAmount = 0.0;
    }
    if (pushingAmount > headerExtent) {
      pushingAmount = headerExtent;
    }

    return StickyHeaderState(
      activeGroupIndex: active,
      pinnedOffset: pinnedOffset,
      pushingGroupIndex: next,
      pushingAmount: pushingAmount,
    );
  }

  /// 内容偏移落在哪一组；组头内部也归本组。
  /// 边界：组 i 的判定区间 [offsets[i], nextOffset) 左端闭、右端开；空组不参与。
  static int groupIndexOfOffset({
    required List<double> groupOffsets,
    required List<HeaderGroup> groups,
    required double contentOffset,
  }) {
    final n = groupOffsets.length < groups.length
        ? groupOffsets.length
        : groups.length;
    var result = -1;
    for (var i = 0; i < n; i++) {
      if (groups[i].itemCount <= 0) {
        continue;
      }
      if (groupOffsets[i] <= contentOffset) {
        result = i;
      }
    }
    return result;
  }

  static int _firstNonEmpty(List<HeaderGroup> groups) {
    for (var i = 0; i < groups.length; i++) {
      if (groups[i].itemCount > 0) {
        return i;
      }
    }
    return -1;
  }
}

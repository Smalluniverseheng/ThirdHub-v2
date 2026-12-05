// file: lib/core/layout/sticky_header_v2.dart
import 'dart:math' as math;

/// 分组的静态描述。尺寸一律 double，不出现 dart:ui 类型。
///
/// 契约（脏入参一律静默处理，不抛异常）：
/// - collapsedExtent 应 <= headerExtent；若大于，视为“不折叠”。
/// - collapsible == false 时头高恒为 headerExtent，不看滚动位置。
/// - itemCount == 0 的空组整体跳过：不占头高、不占偏移、不参与吸顶。
class HeaderGroup {
  const HeaderGroup({
    required this.index,
    required this.itemCount,
    required this.headerExtent,
    required this.collapsedExtent,
    this.collapsible = true,
  });

  /// 组序号，从 0 开始。求解器返回的 activeGroupIndex / pushingGroupIndex
  /// 是 groups 列表下标；常规用法下 index 与下标相同。
  final int index;
  final int itemCount;
  final double headerExtent;
  final double collapsedExtent;
  final bool collapsible;
}

/// 单帧吸顶求解结果。所有偏移均为逻辑像素（double）。
class StickyHeaderState {
  const StickyHeaderState({
    required this.activeGroupIndex,
    required this.pinnedOffset,
    required this.pushingGroupIndex,
    required this.pushingAmount,
    required this.activeHeaderExtent,
  });

  /// 钉在顶部的组在 groups 中的下标。
  final int activeGroupIndex;

  /// 相对视口顶部偏移：正常为 0，被推走时为负，恒属于 [-handoff, 0]（闭区间）。
  final double pinnedOffset;

  /// 正在推 active 的下一组下标；没有则 null。
  final int? pushingGroupIndex;

  /// 推挤量，恒属于 [0, handoff]（闭区间）。
  final double pushingAmount;

  /// 本帧 active 组的实际头高（已折叠）。
  final double activeHeaderExtent;
}

/// 纯 Dart 吸顶求解器，只依赖 dart:core 与 dart:math。
class StickyHeaderV2 {
  StickyHeaderV2._();

  /// 组偏移 = paddingTop + Σ(前面所有非空组的 (展开头高 + 条目数 × itemExtent))。
  ///
  /// **累加一律用展开头高 headerExtent**：布局阶段的高度是静态的，
  /// 折叠只改变“画出来的样子”与吸顶偏移，不改变下面内容的布局位置。
  /// 因此折叠到 collapsedExtent 时本函数结果不变（有单测证明）。
  ///
  /// 空组（itemCount == 0）跳过，不占头高、不占偏移；其返回值取当前累计值，
  /// 保证返回列表与 groups 下标严格对齐。
  static List<double> buildOffsets({
    required List<HeaderGroup> groups,
    required double itemExtent,
    required double paddingTop,
  }) {
    final List<double> offsets = List<double>.filled(groups.length, paddingTop);
    double running = paddingTop;
    for (int i = 0; i < groups.length; i++) {
      offsets[i] = running;
      final HeaderGroup g = groups[i];
      if (g.itemCount == 0) continue;
      running += g.headerExtent + g.itemCount * itemExtent;
    }
    return offsets;
  }

  /// 本帧实际头高。折叠只向下发生：rawScroll < groupOffset 时 progress = 0。
  ///
  /// - collapsible == false：恒返回 headerExtent（不看 rawScroll）。
  /// - collapseDistance <= 0：直接返回 collapsedExtent（“一进来就折完”，不除零、不抛）。
  /// - collapsedExtent > headerExtent：静默取 headerExtent（宁可不折叠，也不能算成负高度）。
  /// - progress 先 clamp 到闭区间 [0.0, 1.0] 再算高度。
  ///   标准库没有命名 clamp01 API，这里用 dart:core 的 num.clamp(0.0, 1.0).toDouble() 替代。
  static double resolvedHeaderExtent(
    HeaderGroup g,
    double rawScroll, {
    required double groupOffset,
    required double collapseDistance,
  }) {
    if (!g.collapsible) return g.headerExtent;
    if (collapseDistance <= 0.0) return g.collapsedExtent;

    // 静默夹紧脏入参：min 后 low <= headerExtent，保证结果恒 >= 0。
    final double low = math.min(g.collapsedExtent, g.headerExtent);
    final double progress = ((rawScroll - groupOffset) / collapseDistance)
        .clamp(0.0, 1.0)
        .toDouble();
    return g.headerExtent + (low - g.headerExtent) * progress;
  }

  /// 吸顶求解。顺序不可颠倒：先算 active 实际头高 → 再算 handoff → 最后算偏移。
  ///
  /// active 判定：组偏移 <= scrollOffset 的最后一个非空组（闭区间，取等号）；
  /// 没有满足的取第一个非空组；全空返回 (0, 0, null, 0, 0) 且不抛。
  ///
  /// 交接量 handoff = min(activeHeaderExtent, nextHeaderExtent)（取较小值）。
  /// - delta > handoff：无推挤（开区间，严格大于）。
  /// - 0 <= delta <= handoff：推挤中（两端均为闭区间）。
  /// - delta < 0：下一组已接管，按契约不应发生；按“无推挤”处理以免出现正偏移。
  ///
  /// pushingAmount 与 pinnedOffset 各自独立计算后再夹紧，不用 -pinnedOffset 互推。
  static StickyHeaderState solve({
    required List<HeaderGroup> groups,
    required double scrollOffset,
    required double itemExtent,
    required double paddingTop,
    required double collapseDistance,
  }) {
    final List<double> offsets = buildOffsets(
      groups: groups,
      itemExtent: itemExtent,
      paddingTop: paddingTop,
    );

    final List<int> nonEmpty = <int>[];
    for (int i = 0; i < groups.length; i++) {
      if (groups[i].itemCount > 0) nonEmpty.add(i);
    }
    if (nonEmpty.isEmpty) {
      return const StickyHeaderState(
        activeGroupIndex: 0,
        pinnedOffset: 0.0,
        pushingGroupIndex: null,
        pushingAmount: 0.0,
        activeHeaderExtent: 0.0,
      );
    }

    int activePos = nonEmpty.first;
    for (final int pos in nonEmpty) {
      if (offsets[pos] <= scrollOffset) {
        activePos = pos;
      } else {
        break;
      }
    }

    // 优先级 1/3：本帧实际头高（折叠后），先算，绝不能用上一帧的值。
    final double activeExtent = resolvedHeaderExtent(
      groups[activePos],
      scrollOffset,
      groupOffset: offsets[activePos],
      collapseDistance: collapseDistance,
    );

    int? nextPos;
    for (final int pos in nonEmpty) {
      if (pos > activePos) {
        nextPos = pos;
        break;
      }
    }
    if (nextPos == null) {
      return StickyHeaderState(
        activeGroupIndex: activePos,
        pinnedOffset: 0.0,
        pushingGroupIndex: null,
        pushingAmount: 0.0,
        activeHeaderExtent: activeExtent,
      );
    }

    // 优先级 2/3：下一组本帧实际头高，交接量取两者较小值。
    final double nextExtent = resolvedHeaderExtent(
      groups[nextPos],
      scrollOffset,
      groupOffset: offsets[nextPos],
      collapseDistance: collapseDistance,
    );
    final double handoff = math.min(activeExtent, nextExtent);
    final double delta = offsets[nextPos] - scrollOffset;

    if (delta < 0.0 || delta > handoff) {
      // delta < 0：active 选择规则保证下一组偏移必 > scrollOffset，
      // 这里只是防御性分支；按无推挤处理，避免 pinnedOffset 变成正数。
      return StickyHeaderState(
        activeGroupIndex: activePos,
        pinnedOffset: 0.0,
        pushingGroupIndex: null,
        pushingAmount: 0.0,
        activeHeaderExtent: activeExtent,
      );
    }

    // delta 属于 [0, handoff]（闭区间两端）：推挤中。两量各算各的再夹紧。
    final double pinned = (delta - handoff)
        .clamp(-handoff, 0.0)
        .toDouble();
    final double pushing = delta.clamp(0.0, handoff).toDouble();
    return StickyHeaderState(
      activeGroupIndex: activePos,
      pinnedOffset: pinned,
      pushingGroupIndex: nextPos,
      pushingAmount: pushing,
      activeHeaderExtent: activeExtent,
    );
  }

  /// 反向查询：某个内容偏移落在哪一组，组头内部归本组。
  ///
  /// - offset < paddingTop：返回第一个非空组（严格小于，开区间上界）。
  /// - 每组占 [groupOffset, groupOffset + 展开头高 + 条目数 × itemExtent)，左闭右开。
  /// - offset 超过末尾：返回最后一个非空组。
  /// - 全空：返回 0。
  static int groupIndexOfOffset({
    required List<HeaderGroup> groups,
    required double offset,
    required double itemExtent,
    required double paddingTop,
  }) {
    final List<double> offsets = buildOffsets(
      groups: groups,
      itemExtent: itemExtent,
      paddingTop: paddingTop,
    );
    final List<int> nonEmpty = <int>[];
    for (int i = 0; i < groups.length; i++) {
      if (groups[i].itemCount > 0) nonEmpty.add(i);
    }
    if (nonEmpty.isEmpty) return 0;
    if (offset < paddingTop) return nonEmpty.first;

    for (final int pos in nonEmpty) {
      final HeaderGroup g = groups[pos];
      final double end = offsets[pos] + g.headerExtent + g.itemCount * itemExtent;
      if (offset < end) return pos;
    }
    return nonEmpty.last;
  }
}

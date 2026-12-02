// file: lib/core/image/thumb_tier.dart
//
// 依赖约束：本文件只依赖 `dart:core`，不 import dart:ui / dart:io / flutter/widgets。

/// 缩略图层级。数值越大越清晰（`index` 即单调序，可直接比较大小）。
enum ThumbTier { placeholder, preview, full }

/// 每层的边长（逻辑像素）与"是否算清晰"。
class TierSpec {
  const TierSpec({required this.edge, required this.isSharp});

  /// 边长，单位：逻辑像素（px）。
  final int edge;

  /// 该层是否已算清晰（可用于决定是否还要继续升级）。
  final bool isSharp;

  @override
  String toString() => 'TierSpec(edge: $edge, isSharp: $isSharp)';
}

/// 固定的三层规格与层级选择策略。
class ThumbTiers {
  const ThumbTiers._();

  /// 固定的三层规格：placeholder=32(不清晰) / preview=128(不清晰) / full=512(清晰)。
  ///
  /// 约定：`edge` 随 `ThumbTier.index` 单调递增，[tierFor] 依赖此不变量做线性扫描。
  static const Map<ThumbTier, TierSpec> specs = <ThumbTier, TierSpec>{
    ThumbTier.placeholder: TierSpec(edge: 32, isSharp: false),
    ThumbTier.preview: TierSpec(edge: 128, isSharp: false),
    ThumbTier.full: TierSpec(edge: 512, isSharp: true),
  };

  /// 允许的最小"需要边长"，单位：px。
  ///
  /// 即使格子只有 8px，也不接受低于 64px 的图（避免放到大屏上糊成一片）。
  static const int minRequiredEdge = 64;

  /// 取某层的规格。
  static TierSpec of(ThumbTier tier) => specs[tier]!;

  /// 升级是否合法：只能 placeholder→preview→full 逐级或跨级上升，**永不下降**。
  ///
  /// 同级（含 `from == to`）不算升级。
  static bool canUpgrade(ThumbTier from, ThumbTier to) => to.index > from.index;

  /// 选择"够用就好"的层级：给定格子边长 [cellEdge] 与设备像素比 [dpr]，
  /// 返回 `edge >= max(64, ceil(cellEdge * dpr))` 的最小层级；都不够就返回 full。
  ///
  /// 脏入参策略（不抛异常）：
  /// - `dpr <= 0` / `dpr` 非有限 → 按 `1.0` 处理；
  /// - `cellEdge <= 0` / 非有限 → 夹到 `1.0`。
  ///
  /// 注意：这里必须用 `ceil` 而不是 `toInt()`，否则 128.1px 的需求会被截断成 128，
  /// 选到刚好不够的 preview（"差一点点就清晰"的经典回归）。
  static ThumbTier tierFor({required double cellEdge, required double dpr}) {
    final double safeDpr = (dpr.isFinite && dpr > 0) ? dpr : 1.0;
    final double safeCellEdge =
        (cellEdge.isFinite && cellEdge > 0) ? cellEdge : 1.0;

    final double product = safeCellEdge * safeDpr;
    // 极端入参（1e300 * 1e300）会溢出成 Infinity，`ceil()` 对 Infinity 会抛
    // UnsupportedError，所以先兜住：直接给最高层级。
    if (!product.isFinite) {
      return ThumbTier.full;
    }

    // 向上取整：宁可多要 1px，也不能少 1px。
    int requiredEdge = product.ceil();
    if (requiredEdge < minRequiredEdge) {
      requiredEdge = minRequiredEdge;
    }

    for (final ThumbTier tier in ThumbTier.values) {
      final TierSpec spec = specs[tier]!;
      if (spec.edge >= requiredEdge) {
        return tier;
      }
    }
    // 所有层级都不够（例如 4K 屏上的超大格子）：直接给最高层级。
    return ThumbTier.full;
  }
}

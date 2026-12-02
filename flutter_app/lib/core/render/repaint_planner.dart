// file: lib/core/render/repaint_planner.dart

import 'dart:math' as math;

/// item 的内容种类：决定"它天然会不会独立重绘"。
enum ItemKind {
  staticText,
  staticImage,
  animatedImage,
  liveCounter,
  videoSurface,
  shimmer,
}

class ItemInfo {
  const ItemInfo({
    required this.key,
    required this.index,
    required this.kind,
    required this.height,
    required this.updateHz,
    required this.visibleRatio,
    required this.sizeStable,
    required this.isClipped,
  });

  /// 稳定唯一键，用于输出。
  final String key;

  /// 在列表中的下标，用于平票与 cacheExtent 计算。
  final int index;

  final ItemKind kind;

  /// 当前项高度（逻辑像素）。
  final double height;

  /// 内容平均更新频率（0 = 完全静态）。
  final double updateHz;

  /// 当前在视口内的可见比例 [0,1]。
  final double visibleRatio;

  /// 尺寸/布局是否稳定。
  final bool sizeStable;

  /// 是否被父层裁剪掉大半。
  final bool isClipped;

  @override
  bool operator ==(Object other) {
    return identical(this, other) ||
        (other is ItemInfo &&
            other.key == key &&
            other.index == index &&
            other.kind == kind &&
            other.height == height &&
            other.updateHz == updateHz &&
            other.visibleRatio == visibleRatio &&
            other.sizeStable == sizeStable &&
            other.isClipped == isClipped);
  }

  @override
  int get hashCode => Object.hash(
        key,
        index,
        kind,
        height,
        updateHz,
        visibleRatio,
        sizeStable,
        isClipped,
      );

  @override
  String toString() {
    return 'ItemInfo(key: $key, index: $index, kind: $kind, height: $height, '
        'updateHz: $updateHz, visibleRatio: $visibleRatio, '
        'sizeStable: $sizeStable, isClipped: $isClipped)';
  }
}

enum BoundaryReason {
  animated,
  liveUpdate,
  videoTexture,
  notNeeded,
  unstableSize,
  offscreen,
  overBudget,
}

class RepaintPlan {
  const RepaintPlan({
    required this.boundaryKeys,
    required this.reasons,
    required this.cacheExtent,
    required this.layerCount,
    required this.droppedByBudget,
    required this.skippedStable,
  });

  /// 要包 RepaintBoundary 的 key，按决策顺序排列。
  final List<String> boundaryKeys;

  /// 每个入参 key 的判定理由（含被拒的）。
  final Map<String, BoundaryReason> reasons;

  /// 建议的 cacheExtent（px）。
  final double cacheExtent;

  /// = boundaryKeys.length。
  final int layerCount;

  /// 因预算被砍掉的条数。
  final int droppedByBudget;

  /// 因"静态/文字不值得"而不纳入的条数。
  final int skippedStable;

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    if (other is! RepaintPlan) return false;
    if (cacheExtent != other.cacheExtent ||
        layerCount != other.layerCount ||
        droppedByBudget != other.droppedByBudget ||
        skippedStable != other.skippedStable) {
      return false;
    }
    if (boundaryKeys.length != other.boundaryKeys.length) return false;
    for (var i = 0; i < boundaryKeys.length; i++) {
      if (boundaryKeys[i] != other.boundaryKeys[i]) return false;
    }
    if (reasons.length != other.reasons.length) return false;
    for (final entry in reasons.entries) {
      if (other.reasons[entry.key] != entry.value) return false;
    }
    return true;
  }

  @override
  int get hashCode {
    var result = Object.hash(
      cacheExtent,
      layerCount,
      droppedByBudget,
      skippedStable,
    );
    for (final key in boundaryKeys) {
      result = Object.hash(result, key);
    }
    for (final entry in reasons.entries) {
      result = Object.hash(result, entry.key, entry.value);
    }
    return result;
  }

  @override
  String toString() {
    return 'RepaintPlan(boundaryKeys: $boundaryKeys, cacheExtent: $cacheExtent, '
        'layerCount: $layerCount, droppedByBudget: $droppedByBudget, '
        'skippedStable: $skippedStable)';
  }
}

/// 预算竞争者。rank: 0 = animated, 1 = liveUpdate。
class _Competitor {
  const _Competitor(this.item, this.rank);

  final ItemInfo item;
  final int rank;
}

class RepaintPlanner {
  RepaintPlanner({
    this.maxExtraLayers = 24,
    this.minAnimatedHz = 2.0,
    this.minVisibleRatio = 0.15,
    this.baseCacheExtent = 250.0,
    this.maxCacheExtent = 1200.0,
  });

  /// 本次允许新增的 boundary 数（不含默认层）。
  final double maxExtraLayers;

  /// >= 这个频率才算"持续动画"。
  final double minAnimatedHz;

  /// 低于此可见比例不包。
  final double minVisibleRatio;

  /// 一屏外的预取距离。
  final double baseCacheExtent;

  final double maxCacheExtent;

  /// 主入口：同输入多次调用返回等价结果，boundaryKeys 顺序稳定。
  RepaintPlan plan({
    required List<ItemInfo> items,
    required double viewportHeight,
  }) {
    // viewportHeight 不参与任何判定规则，保留参数以维持调用约定；0/负数均可安全传入。
    final seenKeys = <String>{};
    final uniqueItems = <ItemInfo>[];
    for (final item in items) {
      if (seenKeys.add(item.key)) {
        uniqueItems.add(item);
      }
    }

    final reasons = <String, BoundaryReason>{};
    final videos = <ItemInfo>[];
    final competitors = <_Competitor>[];
    var skippedStable = 0;

    for (final item in uniqueItems) {
      // 规则 1：硬排除，先排除再打分；同命中时 offscreen 优先（按规则书写顺序）。
      if (item.visibleRatio < minVisibleRatio) {
        reasons[item.key] = BoundaryReason.offscreen;
        continue;
      }
      if (!item.sizeStable) {
        reasons[item.key] = BoundaryReason.unstableSize;
        continue;
      }

      // 规则 2：纹理类必包，且不与 animated / liveUpdate 竞争预算。
      if (item.kind == ItemKind.videoSurface) {
        reasons[item.key] = BoundaryReason.videoTexture;
        videos.add(item);
        continue;
      }

      // 规则 5 的 staticText 覆盖：文字重绘便宜，即使高频也不独立成层。
      if (item.kind == ItemKind.staticText) {
        reasons[item.key] = BoundaryReason.notNeeded;
        skippedStable++;
        continue;
      }

      // 规则 3：持续动画。
      final isAnimatedKind = item.kind == ItemKind.animatedImage ||
          item.kind == ItemKind.shimmer;
      if (isAnimatedKind || item.updateHz >= minAnimatedHz) {
        reasons[item.key] = BoundaryReason.animated;
        competitors.add(_Competitor(item, 0));
        continue;
      }

      // 规则 4：低频但独立更新；sizeStable 已在规则 1 保证。
      if (item.updateHz > 0) {
        reasons[item.key] = BoundaryReason.liveUpdate;
        competitors.add(_Competitor(item, 1));
        continue;
      }

      // 规则 5：静态，独立成层没有收益。
      reasons[item.key] = BoundaryReason.notNeeded;
      skippedStable++;
    }

    // 规则 6：排序键 = rank 升序（animated 优先）→ updateHz 降序 → index 升序。
    competitors.sort((a, b) {
      final rankCompare = a.rank.compareTo(b.rank);
      if (rankCompare != 0) return rankCompare;
      final hzCompare = b.item.updateHz.compareTo(a.item.updateHz);
      if (hzCompare != 0) return hzCompare;
      return a.item.index.compareTo(b.item.index);
    });

    // 规则 8：输出顺序只由规则决定；纹理内部按 index 升序。
    videos.sort((a, b) => a.index.compareTo(b.index));
    final boundaryKeys = <String>[];
    for (final video in videos) {
      boundaryKeys.add(video.key);
    }

    final budget = math.max(0, maxExtraLayers.floor());
    var spent = 0;
    var droppedByBudget = 0;
    for (final competitor in competitors) {
      if (spent < budget) {
        boundaryKeys.add(competitor.item.key);
        spent++;
      } else {
        reasons[competitor.item.key] = BoundaryReason.overBudget;
        droppedByBudget++;
      }
    }

    // 规则 7：可见项按可见比例加权求行高。
    var weightSum = 0.0;
    var weightedHeight = 0.0;
    for (final item in uniqueItems) {
      if (item.visibleRatio > 0) {
        weightSum += item.visibleRatio;
        weightedHeight += item.height * item.visibleRatio;
      }
    }
    // dart:math 没有 clampDouble（那是 package:flutter/foundation 的），且
    // num.clamp 会把 NaN 原样透传，所以这里手写夹取。
    final double hi = (maxCacheExtent.isFinite && maxCacheExtent > 0)
        ? maxCacheExtent
        : 0.0;
    final cacheExtent = weightSum <= 0
        ? baseCacheExtent
        : _clamp(baseCacheExtent + weightedHeight / weightSum, 0.0, hi);

    return RepaintPlan(
      boundaryKeys: List<String>.unmodifiable(boundaryKeys),
      reasons: Map<String, BoundaryReason>.unmodifiable(reasons),
      cacheExtent: cacheExtent,
      layerCount: boundaryKeys.length,
      droppedByBudget: droppedByBudget,
      skippedStable: skippedStable,
    );
  }
}

/// 夹取到 [lo, hi]：NaN 落 lo，绝不用 num.clamp（它会透传 NaN）。
double _clamp(double v, double lo, double hi) {
  if (v.isNaN) return lo;
  if (v < lo) return lo;
  if (v > hi) return hi;
  return v;
}

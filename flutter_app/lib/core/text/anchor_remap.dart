import 'dart:math' as math;

import 'text_block_layout.dart';

/// 映射策略与阈值。
class RemapConfig {
  const RemapConfig({
    this.viewportExtent = 0.0, // 视口高度，用于末屏夹取；<=0 表示不夹
    this.keepFractionTop = true, // true: 锚点放回视口顶端；false: 保持块内比例到视口中心
    this.minTrust = 0.5, // 低于该可信度不写回控制器
  });

  final double viewportExtent;
  final bool keepFractionTop;
  final double minTrust;

  RemapConfig copyWith({
    double? viewportExtent,
    bool? keepFractionTop,
    double? minTrust,
  }) {
    return RemapConfig(
      viewportExtent: viewportExtent ?? this.viewportExtent,
      keepFractionTop: keepFractionTop ?? this.keepFractionTop,
      minTrust: minTrust ?? this.minTrust,
    );
  }
}

/// 一次映射的产物：新 offset + 这次可信不可信。
class RemapResult {
  const RemapResult({
    required this.offset,
    required this.trust,
    required this.estimated,
    required this.anchorBlock,
    required this.anchorFraction,
    this.rejectReason,
  });

  /// 新的滚动偏移，已夹到 [0, max(0, newContentHeight - viewport)]。
  final double offset;

  /// 0.0~1.0。
  final double trust;

  /// 新布局是估算的（字高按 scale 线性放大）而非实测。
  final bool estimated;

  /// 命中的块下标（新布局里）；空布局为 -1。
  final int anchorBlock;

  /// 命中的块内比例。
  final double anchorFraction;

  /// 'empty-layout' / 'low-trust' / null。
  final String? rejectReason;

  @override
  String toString() =>
      'RemapResult(offset=$offset, trust=$trust, estimated=$estimated, '
      'block=$anchorBlock, f=$anchorFraction, reject=$rejectReason)';
}

/// 核心：旧 offset + 旧布局 + 新布局 → 新 offset。
/// 锚点是「块下标 + 块内比例」，不是 offset*k；同一字符位置缩放后仍落在同一字符位置。
class AnchorRemapper {
  const AnchorRemapper({this.config = const RemapConfig()});

  final RemapConfig config;

  RemapResult remap({
    required double oldOffset,
    required BlockLayout oldLayout,
    required BlockLayout newLayout,
    required bool newIsEstimated,
  }) {
    final oldCount = oldLayout.blockCount;
    final newCount = newLayout.blockCount;
    if (oldCount == 0 || newCount == 0) {
      return RemapResult(
        offset: 0.0,
        trust: 0.0,
        estimated: newIsEstimated,
        anchorBlock: -1,
        anchorFraction: 0.0,
        rejectReason: 'empty-layout',
      );
    }

    var trust = 1.0;
    if (newIsEstimated) {
      trust *= 0.6;
    }

    final oldIndex = oldLayout.blockIndexAt(oldOffset);
    final fraction = oldLayout.fractionInBlock(oldOffset);
    final oldBlock = oldLayout.blocks[oldIndex];

    // 字符区间对齐：块数变化/重排时字符区间是唯一稳定坐标。
    final aligned = _alignByCharRange(newLayout, oldBlock.charStart);
    final newIndex = aligned ?? math.min(oldIndex, newCount - 1);
    if (aligned == null) {
      trust *= 0.5;
    }

    final anchorHeight = newLayout.blocks[newIndex].height;
    // 「高为 0」与「块数不一致」共用一次扣分，不重复扣。
    if (!(anchorHeight > 0.0) || newCount != oldCount) {
      trust *= 0.5;
    }
    if (!oldOffset.isFinite ||
        oldOffset < 0.0 ||
        oldOffset > oldLayout.contentHeight) {
      trust *= 0.7;
    }
    if (_heightRatioOutOfBand(oldLayout, newLayout, oldIndex, newIndex)) {
      trust *= 0.8;
    }
    if (!trust.isFinite) {
      trust = 0.0;
    }
    if (trust < 0.0) {
      trust = 0.0;
    }
    if (trust > 1.0) {
      trust = 1.0;
    }

    var offset = newLayout.tops[newIndex] + fraction * anchorHeight;
    if (!offset.isFinite) {
      offset = 0.0;
    }
    if (!config.keepFractionTop) {
      final vp = config.viewportExtent;
      if (vp.isFinite && vp > 0.0) {
        // 把块内比例 f 从视口顶端挪到视口中心。
        offset -= vp * (0.5 - fraction);
      }
    }
    if (!offset.isFinite) {
      offset = 0.0;
    }
    final maxOffset =
        _maxOffsetFor(newLayout.contentHeight, config.keepFractionTop);
    if (offset < 0.0) {
      offset = 0.0;
    }
    if (offset > maxOffset) {
      offset = maxOffset;
    }

    return RemapResult(
      offset: offset,
      trust: trust,
      estimated: newIsEstimated,
      anchorBlock: newIndex,
      anchorFraction: fraction,
      rejectReason: trust < config.minTrust ? 'low-trust' : null,
    );
  }

  /// 用缩放系数估算新布局：块数不变、字符区间不变，仅高度线性缩放。
  BlockLayout estimateLayout({
    required BlockLayout oldLayout,
    required double oldScale,
    required double newScale,
  }) {
    var k = newScale / oldScale;
    if (!k.isFinite || k <= 0.0) {
      k = 1.0;
    }
    final scaled = <TextBlock>[];
    for (final b in oldLayout.blocks) {
      final h = b.height * k;
      scaled.add(TextBlock(
        charStart: b.charStart,
        charEnd: b.charEnd,
        height: h.isFinite ? h : 0.0,
      ));
    }
    return BlockLayout.fromBlocks(scaled);
  }

  /// 新布局里覆盖 [charStart] 的块；找不到返回 null。
  int? _alignByCharRange(BlockLayout layout, int charStart) {
    final list = layout.blocks;
    for (var i = 0; i < list.length; i++) {
      final b = list[i];
      if (b.charStart <= charStart && charStart < b.charEnd) {
        return i;
      }
    }
    return null;
  }

  /// 锚点块的新旧高度比偏离整体缩放比 50% 以上 → 布局另有变化（重排、图片高度、换行）。
  bool _heightRatioOutOfBand(
    BlockLayout oldLayout,
    BlockLayout newLayout,
    int oldIndex,
    int newIndex,
  ) {
    final oh = oldLayout.blocks[oldIndex].height;
    final nh = newLayout.blocks[newIndex].height;
    if (!(oh > 0.0) || !(nh > 0.0)) {
      return false;
    }
    final oc = oldLayout.contentHeight;
    final nc = newLayout.contentHeight;
    if (!(oc > 0.0) || !(nc > 0.0)) {
      return false;
    }
    final k = nc / oc;
    if (!k.isFinite || k <= 0.0) {
      return false;
    }
    final r = nh / oh;
    if (!r.isFinite) {
      return false;
    }
    return (r / k - 1.0).abs() > 0.5;
  }

  /// 末屏夹取上限；viewportExtent <= 0 视为不夹。
  /// [topAnchored] 为 false（锚点压视口中线）时上限放宽到 contentHeight：
  /// 中线对齐本身就要把 offset 推过「末屏顶端」这条线，否则结果会被末屏上限吃掉。
  double _maxOffsetFor(double contentHeight, bool topAnchored) {
    if (!contentHeight.isFinite || contentHeight <= 0.0) {
      return 0.0;
    }
    final vp = config.viewportExtent;
    if (!vp.isFinite || vp <= 0.0) {
      return contentHeight;
    }
    if (!topAnchored) {
      return contentHeight;
    }
    final m = contentHeight - vp;
    return m > 0.0 ? m : 0.0;
  }
}

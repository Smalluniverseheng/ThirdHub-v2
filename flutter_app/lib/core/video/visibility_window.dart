// file: lib/core/video/visibility_window.dart
import 'visibility_arbiter.dart';

/// 某一帧的视口：内容坐标系下的滚动偏移 + 视口高度 + 注入时间戳。
class ViewportSnapshot {
  final double scrollOffsetPx;
  final double viewportHeightPx;
  final int atMs;

  const ViewportSnapshot({
    required this.scrollOffsetPx,
    required this.viewportHeightPx,
    required this.atMs,
  });
}

/// 卡片在列表内容坐标系中的盒子，与滚动偏移无关。
class CardBox {
  final String key;
  final double topPx;
  final double heightPx;

  const CardBox({
    required this.key,
    required this.topPx,
    required this.heightPx,
  });
}

class VisibilityCalculator {
  const VisibilityCalculator();

  /// 可见比例 = 交集高度 / 卡高度，clamp 到 [0,1]；
  /// 中心距离 = 卡中心与视口中心的像素差绝对值。
  /// 标准库没有安全除法，这里用 heightPx <= 0 的显式分支替代，杜绝 NaN/Infinity。
  /// 只返回 visibleRatio > 0 的卡，避免不可见卡每帧刷报告。
  List<CardVisibility> compute({
    required ViewportSnapshot viewport,
    required List<CardBox> boxes,
  }) {
    final List<CardVisibility> result = <CardVisibility>[];
    final double viewportTop = viewport.scrollOffsetPx;
    final double viewportBottom = viewportTop + viewport.viewportHeightPx;
    final double viewportCenter = viewportTop + viewport.viewportHeightPx / 2.0;

    for (final CardBox box in boxes) {
      if (box.heightPx <= 0) continue;
      final double cardBottom = box.topPx + box.heightPx;
      final double top = box.topPx > viewportTop ? box.topPx : viewportTop;
      final double bottom = cardBottom < viewportBottom ? cardBottom : viewportBottom;
      final double overlap = bottom - top;
      if (overlap <= 0) continue;

      double ratio = overlap / box.heightPx;
      // clamp(0,1) 的显式写法，保证返回类型为 double 而非 num。
      if (ratio > 1) ratio = 1;
      if (ratio <= 0) continue;

      final double cardCenter = box.topPx + box.heightPx / 2.0;
      final double distance = (cardCenter - viewportCenter).abs();
      result.add(CardVisibility(
        key: box.key,
        visibleRatio: ratio,
        centerDistancePx: distance,
        atMs: viewport.atMs,
      ));
    }
    return result;
  }
}

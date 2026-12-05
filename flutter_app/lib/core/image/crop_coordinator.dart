// file: lib/core/image/crop_coordinator.dart

import 'exif_orientation.dart';

/// 「用户在显示图上拖出来的框」+ 原图信息。
///
/// [displayRect] 用的是**显示坐标系**（已按 orientation 旋转/镜像后的像素），
/// 真正取像素时必须经 [rawCropOf] 换算回**原图坐标系**。
class CropTarget {
  final RectI displayRect;
  final SizeI rawSize;
  final ExifOrientation orientation;

  const CropTarget({
    required this.displayRect,
    required this.rawSize,
    required this.orientation,
  });

  /// 当前方向的显示尺寸（5~8 宽高互换）。
  SizeI get displayedViewSize => displayedSize(rawSize, orientation);

  CropTarget copyWith({
    RectI? displayRect,
    SizeI? rawSize,
    ExifOrientation? orientation,
  }) {
    return CropTarget(
      displayRect: displayRect ?? this.displayRect,
      rawSize: rawSize ?? this.rawSize,
      orientation: orientation ?? this.orientation,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is CropTarget &&
      other.displayRect == displayRect &&
      other.rawSize == rawSize &&
      other.orientation == orientation;

  @override
  int get hashCode => Object.hash(displayRect, rawSize, orientation);

  @override
  String toString() => 'CropTarget(displayRect: $displayRect, '
      'rawSize: $rawSize, orientation: $orientation)';
}

/// 真正要裁的原图区域。顺序固定：先 [normalize]（容错用户拖出的反向框），
/// 再 [toRaw]（显示坐标 -> 原图坐标），最后 [clampToSize]（防越界 + 防 0 宽高）。
RectI rawCropOf(CropTarget target) {
  final RectI normalized = normalize(target.displayRect);
  final RectI raw = toRaw(normalized, target.rawSize, target.orientation);
  return clampToSize(raw, target.rawSize);
}

/// 原图尺寸变化（重新解码 / 换缩略图）时保持「裁的是同一块画面」。
///
/// 为什么**按比例**而不是按绝对值：`displayRect` 的单位是显示像素，
/// 而显示像素的密度随原图分辨率变化；同一块画面在 1000px 与 2000px 的原图上
/// 像素坐标本来就差一倍。按比例缩放才能让「相对位置 + 相对大小」不变，
/// 按绝对值平移/不变会让框跑到画面另一处（大图上几乎必然裁错内容）。
CropTarget resized(CropTarget target, SizeI newRawSize) {
  final SizeI oldView = displayedSize(target.rawSize, target.orientation);
  final SizeI newView = displayedSize(newRawSize, target.orientation);
  final RectI r = normalize(target.displayRect);
  final RectI scaled = RectI(
    _scaleCoordinate(r.left, newView.width, oldView.width),
    _scaleCoordinate(r.top, newView.height, oldView.height),
    _scaleCoordinate(r.right, newView.width, oldView.width),
    _scaleCoordinate(r.bottom, newView.height, oldView.height),
  );
  return CropTarget(
    displayRect: clampToSize(scaled, newView),
    rawSize: newRawSize,
    orientation: target.orientation,
  );
}

/// 用户点「旋转」按钮：显示框跟着转，但仍框住原图上同一块内容。
///
/// 做法：显示框四角 -> 逐个顺时针转 [quarterTurnsClockwise] 次 90°（每转一次坐标系宽高互换）
/// -> 取四角的轴对齐外接框。外接框**恒包含**原框（`newRect ⊇ rotated(rect)`）：
/// 90° 整数倍时旋转后仍是矩形，外接框恰好等于原框，不会缩小哪怕一个像素；
/// 只有把旋转粒度放细到非 90° 时外接框才会「略微变大」，那部分面积是角度量化的必然代价。
/// 原图不重编码，所以 [CropTarget.rawSize] 保持不变，只有 orientation 前进一格。
CropTarget rotated(CropTarget target, int quarterTurnsClockwise) {
  final int turns = ((quarterTurnsClockwise % 4) + 4) % 4;
  if (turns == 0) {
    return target;
  }
  final ExifOrientation next = rotateOrientation(target.orientation, turns);
  final SizeI oldView = displayedSize(target.rawSize, target.orientation);
  final SizeI newView = displayedSize(target.rawSize, next);
  final RectI r = normalize(target.displayRect);

  final List<List<int>> corners = <List<int>>[
    <int>[r.left, r.top],
    <int>[r.right, r.top],
    <int>[r.right, r.bottom],
    <int>[r.left, r.bottom],
  ];

  int minX = 0;
  int minY = 0;
  int maxX = 0;
  int maxY = 0;
  for (int i = 0; i < corners.length; i++) {
    int x = corners[i][0];
    int y = corners[i][1];
    SizeI frame = oldView;
    for (int step = 0; step < turns; step++) {
      // 顺时针 90°：(x, y) -> (frameH - y, x)，随后坐标系宽高互换。
      final int nx = frame.height - y;
      final int ny = x;
      x = nx;
      y = ny;
      frame = SizeI(frame.height, frame.width);
    }
    if (i == 0) {
      minX = x;
      maxX = x;
      minY = y;
      maxY = y;
    } else {
      if (x < minX) minX = x;
      if (x > maxX) maxX = x;
      if (y < minY) minY = y;
      if (y > maxY) maxY = y;
    }
  }

  return CropTarget(
    displayRect: clampToSize(RectI(minX, minY, maxX, maxY), newView),
    rawSize: target.rawSize,
    orientation: next,
  );
}

/// 单一坐标按比例缩放。`oldLength <= 0` 时（无意义的旧尺寸）原样返回，避免除零。
int _scaleCoordinate(int value, int newLength, int oldLength) {
  if (oldLength <= 0 || newLength == oldLength) return value;
  final double scaled = value * newLength / oldLength;
  return scaled.round();
}

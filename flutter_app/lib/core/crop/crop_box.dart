// file: lib/core/crop/crop_box.dart
// 纯 Dart 裁剪框约束求解器：只依赖 dart:core（隐式导入）。
// 不 import Flutter 框架库、平台图形库或任何第三方包；尺寸与坐标一律为 double。
// 全局边界约定：所有区间均为闭区间——框可以贴边（right == imageWidth、
// bottom == imageHeight 合法），最小边长可以恰好等于 minEdge。

/// 图片坐标系下的裁剪框值对象；尺寸与坐标一律使用自定义 double 字段。
class CropBox {
  final double left;
  final double top;
  final double width;
  final double height;

  const CropBox({
    required this.left,
    required this.top,
    required this.width,
    required this.height,
  });

  double get right => left + width;
  double get bottom => top + height;
  double get centerX => left + width / 2;
  double get centerY => top + height / 2;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is CropBox &&
          other.left == left &&
          other.top == top &&
          other.width == width &&
          other.height == height;

  @override
  int get hashCode =>
      left.hashCode ^ top.hashCode ^ width.hashCode ^ height.hashCode;

  @override
  String toString() =>
      'CropBox(left: $left, top: $top, width: $width, height: $height)';
}

/// 比例档位。free 不锁比例；其余数值均为 宽/高。
enum CropAspect { free, square, ratio4x3, ratio16x9, ratio9x16 }

/// 内部用的尺寸对，避免用 List 表达两个 double 带来的动态类型。
class _Extent {
  final double width;
  final double height;
  const _Extent(this.width, this.height);
}

/// 无状态约束求解器。所有入口对非法输入静默夹紧并返回合法值：
/// 不使用 assert（release 会被裁掉），不抛异常，不读时间，不起 Timer。
class CropBoxSolver {
  const CropBoxSolver._();

  // 这里不 import dart:math：用比较运算实现私有 double 版 _min/_max，
  // 静态类型恒为 double，且闭区间语义由本文件注释固定。
  static double _max(double a, double b) => a > b ? a : b;
  static double _min(double a, double b) => a < b ? a : b;

  // NaN / Infinity / 负数 / 0 的图片尺寸一律视为 0，保证后续 maxLeft >= 0。
  static double _imageExtent(double v) => (v.isFinite && v > 0.0) ? v : 0.0;
  static double _minEdge(double v) => (v.isFinite && v > 0.0) ? v : 0.0;

  static bool _isFiniteBox(CropBox b) =>
      b.left.isFinite &&
      b.top.isFinite &&
      b.width.isFinite &&
      b.height.isFinite;

  /// free 返回 null（不能返回 0：0 会让后面的除零/锁比例判断永远为真）。
  /// 其余返回 宽/高：square=1，4:3=4/3，16:9=16/9，9:16=9/16。
  static double? aspectOf(CropAspect a) {
    switch (a) {
      case CropAspect.free:
        return null;
      case CropAspect.square:
        return 1.0;
      case CropAspect.ratio4x3:
        return 4.0 / 3.0;
      case CropAspect.ratio16x9:
        return 16.0 / 9.0;
      case CropAspect.ratio9x16:
        return 9.0 / 16.0;
    }
  }

  /// 把框夹进 [0, imageWidth] × [0, imageHeight]，两端都闭合。
  ///
  /// 1) 先把 width/height 抬到 minEdge（闭区间：等于 minEdge 合法）；
  /// 2) 再夹到不超过图片边长，即 min(max(width, minEdge), imageWidth)；
  ///    两端顺序不能反——图片本身小于 minEdge 时以图片为准；
  /// 3) 最后整体平移 left/top，使 left ∈ [0, imageWidth - width]、
  ///    top ∈ [0, imageHeight - height]，允许贴边相等；
  /// 4) 任何 NaN/Infinity 输入回落到整张图 (0, 0, imageWidth, imageHeight)。
  ///
  /// 幂等：clampToBounds(clampToBounds(x)) == clampToBounds(x)。
  static CropBox clampToBounds({
    required CropBox box,
    required double imageWidth,
    required double imageHeight,
    required double minEdge,
  }) {
    final iw = _imageExtent(imageWidth);
    final ih = _imageExtent(imageHeight);
    final me = _minEdge(minEdge);

    if (!_isFiniteBox(box)) {
      return CropBox(left: 0.0, top: 0.0, width: iw, height: ih);
    }

    final w = _min(_max(box.width, me), iw);
    final h = _min(_max(box.height, me), ih);

    var l = box.left;
    if (l < 0.0) l = 0.0;
    final maxLeft = iw - w; // >= 0，因为 w <= iw
    if (l > maxLeft) l = maxLeft;

    var t = box.top;
    if (t < 0.0) t = 0.0;
    final maxTop = ih - h; // >= 0，因为 h <= ih
    if (t > maxTop) t = maxTop;

    return CropBox(left: l, top: t, width: w, height: h);
  }

  /// 在保持比例的前提下，取"能包住当前框"的方向：
  /// newW = max(max(w, minEdge), max(h, minEdge) * ratio)；
  /// newH = max(max(h, minEdge), newW / ratio)。
  /// 选 max 而不是 min：切换比例时新框必须覆盖旧框，min 会缩小某一轴、
  /// 丢掉用户已经选中的画面；同时先用 max 抬到 minEdge，比例不会被挤歪。
  static _Extent _aspectCover(double w, double h, double ratio, double me) {
    final aw = _max(w, me);
    final ah = _max(h, me);
    final nw = _max(aw, ah * ratio);
    final nh = _max(ah, nw / ratio);
    return _Extent(nw, nh);
  }

  /// 锁比例时以框中心为锚：先按比例调宽高，再 clampToBounds。
  /// 中心锚定只在 clamp 未贴边时严格成立；一旦贴边，边界优先。
  /// free 不改尺寸，只做一次 clampToBounds。
  static CropBox applyAspect({
    required CropBox box,
    required CropAspect aspect,
    required double imageWidth,
    required double imageHeight,
    required double minEdge,
  }) {
    final ratio = aspectOf(aspect);
    if (ratio == null || !_isFiniteBox(box)) {
      return clampToBounds(
        box: box,
        imageWidth: imageWidth,
        imageHeight: imageHeight,
        minEdge: minEdge,
      );
    }

    final ext = _aspectCover(box.width, box.height, ratio, _minEdge(minEdge));
    final cx = box.centerX;
    final cy = box.centerY;
    return clampToBounds(
      box: CropBox(
        left: cx - ext.width / 2.0,
        top: cy - ext.height / 2.0,
        width: ext.width,
        height: ext.height,
      ),
      imageWidth: imageWidth,
      imageHeight: imageHeight,
      minEdge: minEdge,
    );
  }

  /// 整体平移：先算目标 left/top，再对整框做一次 clampToBounds。
  /// 不逐边夹紧——逐边夹紧会在角落让框"缩水"；这里宽度高度保持不变。
  /// 非法 delta（NaN/Infinity）静默视为 0，框本身非法时由 clamp 回落到整张图。
  static CropBox moveBy({
    required CropBox box,
    required double dx,
    required double dy,
    required double imageWidth,
    required double imageHeight,
    required double minEdge,
  }) {
    final ddx = dx.isFinite ? dx : 0.0;
    final ddy = dy.isFinite ? dy : 0.0;
    return clampToBounds(
      box: CropBox(
        left: box.left + ddx,
        top: box.top + ddy,
        width: box.width,
        height: box.height,
      ),
      imageWidth: imageWidth,
      imageHeight: imageHeight,
      minEdge: minEdge,
    );
  }

  /// 四角缩放：corner 归一化到闭区间 [0,3]，0=左上 1=右上 2=右下 3=左下。
  ///
  /// 对角点（anchor）固定：先取夹紧后的输入框，取其相对角为 anchor；
  /// 新框一律由 anchor ± 新宽/高反推 left/top，因此 anchor 不动。
  /// 自由比例：先 max(raw, minEdge) 停在最小边长上不反弹，再 min(可用空间) 贴边。
  /// 锁比例：_aspectCover 保证比例与 minEdge 同时成立，再等比例缩小到可用空间；
  /// 当图片空间本身小于 minEdge 时以图片为准，此时比例仍保持。
  /// 最后统一过一次 clampToBounds（对合法结果为空操作，不破坏对角点）。
  static CropBox resizeByCorner({
    required CropBox box,
    required int corner,
    required double dx,
    required double dy,
    required double imageWidth,
    required double imageHeight,
    required double minEdge,
    CropAspect aspect = CropAspect.free,
  }) {
    final iw = _imageExtent(imageWidth);
    final ih = _imageExtent(imageHeight);
    final me = _minEdge(minEdge);

    if (!_isFiniteBox(box)) {
      return clampToBounds(
        box: box,
        imageWidth: iw,
        imageHeight: ih,
        minEdge: me,
      );
    }

    final c = ((corner % 4) + 4) % 4; // 负数 / >3 都归一化到 [0,3]
    final ratio = aspectOf(aspect);
    final ddx = dx.isFinite ? dx : 0.0;
    final ddy = dy.isFinite ? dy : 0.0;

    // 对角点以"合法输入框"为基准：输入本来越界时先夹紧，此后严格不动。
    final base = clampToBounds(
      box: box,
      imageWidth: iw,
      imageHeight: ih,
      minEdge: me,
    );

    var anchorX = 0.0;
    var anchorY = 0.0;
    var growW = 0.0;
    var growH = 0.0;
    var draggedOnLeft = false;
    var draggedOnTop = false;

    if (c == 0) {
      // 左上：对角点右下；向左/向上拖增大尺寸
      anchorX = base.right;
      anchorY = base.bottom;
      growW = -ddx;
      growH = -ddy;
      draggedOnLeft = true;
      draggedOnTop = true;
    } else if (c == 1) {
      // 右上：对角点左下
      anchorX = base.left;
      anchorY = base.bottom;
      growW = ddx;
      growH = -ddy;
      draggedOnLeft = false;
      draggedOnTop = true;
    } else if (c == 2) {
      // 右下：对角点左上
      anchorX = base.left;
      anchorY = base.top;
      growW = ddx;
      growH = ddy;
      draggedOnLeft = false;
      draggedOnTop = false;
    } else {
      // 左下：对角点右上
      anchorX = base.right;
      anchorY = base.top;
      growW = -ddx;
      growH = ddy;
      draggedOnLeft = true;
      draggedOnTop = false;
    }

    // 在 anchor 固定的前提下，宽/高各自可用的最大空间（闭区间 [0, maxW]）。
    final maxW = draggedOnLeft ? anchorX : iw - anchorX;
    final maxH = draggedOnTop ? anchorY : ih - anchorY;

    final rawW = base.width + growW;
    final rawH = base.height + growH;

    double nw;
    double nh;
    if (ratio == null) {
      nw = _min(_max(rawW, me), maxW);
      nh = _min(_max(rawH, me), maxH);
    } else {
      final ext = _aspectCover(rawW, rawH, ratio, me);
      if (ext.width <= 0.0 || ext.height <= 0.0) {
        nw = 0.0;
        nh = 0.0;
      } else {
        final scale = _min(1.0, _min(maxW / ext.width, maxH / ext.height));
        nw = ext.width * scale;
        nh = ext.height * scale;
      }
    }

    final newLeft = draggedOnLeft ? anchorX - nw : anchorX;
    final newTop = draggedOnTop ? anchorY - nh : anchorY;

    return clampToBounds(
      box: CropBox(left: newLeft, top: newTop, width: nw, height: nh),
      imageWidth: iw,
      imageHeight: ih,
      minEdge: me,
    );
  }

  /// 图片顺时针旋转 quarterTurns 个 90°，把框从旧坐标系换算到新坐标系。
  /// quarterTurns 归一化到闭区间 [0,3]；新图宽高对调（奇数次时）。
  ///
  /// 设旧图 W×H，旧框 (L,T,Wb,Hb)，R=L+Wb，B=T+Hb：
  /// k=0：(L, T, Wb, Hb)，新图 W×H
  /// k=1 顺时针 90°：点 (x,y)->(H-y, x)，故 (H-B, L, Hb, Wb)，新图 H×W
  /// k=2 旋转 180°：点 (x,y)->(W-x, H-y)，故 (W-R, H-B, Wb, Hb)，新图 W×H
  /// k=3 顺时针 270°：点 (x,y)->(y, W-x)，故 (T, W-R, Hb, Wb)，新图 H×W
  ///
  /// 纯坐标换算，不做夹紧（输入越界时换算后仍越界）；非法输入回落到新图整图。
  static CropBox rotate({
    required CropBox box,
    required int quarterTurns,
    required double imageWidth,
    required double imageHeight,
  }) {
    final iw = _imageExtent(imageWidth);
    final ih = _imageExtent(imageHeight);
    final k = ((quarterTurns % 4) + 4) % 4; // 闭区间 [0,3]
    final swapped = (k == 1 || k == 3);
    final newImageWidth = swapped ? ih : iw;
    final newImageHeight = swapped ? iw : ih;

    if (!_isFiniteBox(box)) {
      return CropBox(
        left: 0.0,
        top: 0.0,
        width: newImageWidth,
        height: newImageHeight,
      );
    }

    final l = box.left;
    final t = box.top;
    final w = box.width;
    final h = box.height;
    final r = box.right;
    final b = box.bottom;

    if (k == 0) {
      return CropBox(left: l, top: t, width: w, height: h);
    }
    if (k == 1) {
      return CropBox(left: ih - b, top: l, width: h, height: w);
    }
    if (k == 2) {
      return CropBox(left: iw - r, top: ih - b, width: w, height: h);
    }
    return CropBox(left: t, top: iw - r, width: h, height: w);
  }
}

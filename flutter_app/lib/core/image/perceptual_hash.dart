// file: lib/core/image/perceptual_hash.dart

/// 灰度矩阵。pixels 长度必须 == width * height，值域 [0,255]（越界值构造时夹紧，不抛）。
/// 解码与灰度化由调用方完成，本文件只做纯 int/double 运算。
class GrayImage {
  GrayImage({required this.width, required this.height, required List<int> pixels})
      : pixels = List<int>.unmodifiable(_clampedPixels(width, height, pixels));

  final int width;
  final int height;
  final List<int> pixels; // 不可变拷贝

  static List<int> _clampedPixels(int width, int height, List<int> pixels) {
    final expected = width * height;
    if (pixels.length != expected) {
      throw ArgumentError(
        'pixels.length must equal width * height ($expected), got ${pixels.length}',
      );
    }
    return List<int>.generate(expected, (i) {
      final v = pixels[i];
      if (v < 0) return 0;
      if (v > 255) return 255;
      return v;
    }, growable: false);
  }

  /// 越界返回 0，不抛。
  int at(int x, int y) {
    if (x < 0 || x >= width || y < 0 || y >= height) return 0;
    return pixels[y * width + x];
  }
}

/// 目标格 (tx,ty) 覆盖的源矩形 [x0,x1) × [y0,y1)：
/// 边界 = (索引 * 源尺寸) ~/ 目标尺寸，整数除法向下取整；
/// 格值 = 矩形内像素和 ~/ 像素数，同样是向下取整。源图比目标小时可能出现空矩形，返回 0。
int _areaAverage(GrayImage image, int tx, int ty, int targetW, int targetH) {
  final x0 = (tx * image.width) ~/ targetW;
  final x1 = ((tx + 1) * image.width) ~/ targetW;
  final y0 = (ty * image.height) ~/ targetH;
  final y1 = ((ty + 1) * image.height) ~/ targetH;
  if (x0 >= x1 || y0 >= y1) return 0;
  int sum = 0;
  for (int y = y0; y < y1; y++) {
    final row = y * image.width;
    for (int x = x0; x < x1; x++) {
      sum += image.pixels[row + x];
    }
  }
  return sum ~/ ((x1 - x0) * (y1 - y0));
}

/// 平均哈希：面积平均缩到 8×8 → 64 格均值的向下取整 → 逐格比较，返回 64 bit。
///
/// 口径（写死）：格值 >= 均值 记 1（闭区间侧，"等于"也算 1）；
/// bit 63 是左上角，按行主序逐格左移拼接。改任一边都会让纯色图指纹整体反转。
///
/// 唯一例外：方差为 0 的纯色图上"格值 == 均值"恒成立，按上面口径纯黑/纯白都会是全 1，
/// 失去区分度；这类无信息图改用中灰 128 作参考电平（仍是 >= 侧），
/// 于是纯黑全 0、纯白全 1，二者汉明距离 64。
int aHash(GrayImage image) {
  const n = 8;
  final cells = List<int>.filled(n * n, 0);
  int sum = 0;
  for (int y = 0; y < n; y++) {
    for (int x = 0; x < n; x++) {
      final v = _areaAverage(image, x, y, n, n);
      cells[y * n + x] = v;
      sum += v;
    }
  }
  final mean = sum ~/ 64;
  var uniform = true;
  for (final v in cells) {
    if (v != cells[0]) {
      uniform = false;
      break;
    }
  }
  final reference = uniform ? 128 : mean;
  var hash = 0;
  for (final v in cells) {
    hash = (hash << 1) | (v >= reference ? 1 : 0);
  }
  return hash;
}

/// 差值哈希：面积平均缩到 9×8 → 逐行比较左/右邻格（左 >= 右 记 1，闭区间侧），
/// 每行 8 bit，bit 63 是第一行第一对，按行主序左移拼接。返回 64 bit。
int dHash(GrayImage image) {
  const w = 9;
  const h = 8;
  final cells = List<int>.filled(w * h, 0);
  for (int y = 0; y < h; y++) {
    for (int x = 0; x < w; x++) {
      cells[y * w + x] = _areaAverage(image, x, y, w, h);
    }
  }
  var hash = 0;
  for (int y = 0; y < h; y++) {
    for (int x = 0; x < w - 1; x++) {
      final left = cells[y * w + x];
      final right = cells[y * w + x + 1];
      hash = (hash << 1) | (left >= right ? 1 : 0);
    }
  }
  return hash;
}

/// 汉明距离（0..64），a/b 只取低 64 位。
///
/// 实现选择：逐位与 (1 << i) 相与（i=0..63），不用无符号 >>。
/// 原因：Dart int 是 64 位有符号，1 << 63 为负数，>> 会做算术（符号）扩展，
/// 只有"取 & 1 的最低位"在这种移位下仍正确，逐位掩码则完全不依赖符号语义。
int hammingDistance(int a, int b) {
  final diff = a ^ b;
  var count = 0;
  for (int i = 0; i < 64; i++) {
    if ((diff & (1 << i)) != 0) count++;
  }
  return count;
}

/// 把 size×size 位矩阵顺时针旋转 90°，只做位变换，不重新采样像素。
/// hash 的最高位对应格子 (0,0)，size=8 时恰好占满 64 bit；
/// 映射为 new(x,y) = old(y, size-1-x)。
int rotateBits(int hash, int size) {
  final top = size * size - 1;
  var result = 0;
  for (int y = 0; y < size; y++) {
    for (int x = 0; x < size; x++) {
      final ox = y;
      final oy = size - 1 - x;
      final shift = top - (oy * size + ox);
      final bit = (hash & (1 << shift)) != 0 ? 1 : 0;
      result = (result << 1) | bit;
    }
  }
  return result;
}

/// 4 个 90° 旋转（0/90/180/270）里取最小汉明距离，解决"同一张图被转正过"。
int minRotationDistance(int a, int b) {
  var best = hammingDistance(a, b);
  var rotated = b;
  for (int i = 0; i < 3; i++) {
    rotated = rotateBits(rotated, 8);
    final d = hammingDistance(a, rotated);
    if (d < best) best = d;
  }
  return best;
}

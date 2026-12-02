// file: lib/core/theme/oklch_lerp.dart
import 'dart:math' as math;

/// sRGB 值对象。r/g/b 的合法区间是 [0,1]（闭区间），不是 0..255。
/// 越界值只会在 OKLCH 往返/色域映射的中间步骤出现，见 [oklchToSrgb]。
class Srgb {
  const Srgb(this.r, this.g, this.b);

  final double r;
  final double g;
  final double b;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is Srgb && other.r == r && other.g == g && other.b == b);

  @override
  int get hashCode => Object.hash(r, g, b);

  @override
  String toString() => 'Srgb($r, $g, $b)';
}

/// OKLCH 值对象。L ∈ [0,1]（闭区间），C ∈ [0,+∞)（含 0 的闭区间），
/// h ∈ [0,360)（左闭右开；h == 360 规整为 0）。
class Oklch {
  const Oklch(this.l, this.c, this.h);

  final double l;
  final double c;
  final double h;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is Oklch &&
          other.l == l &&
          other.c == c &&
          other.h == h);

  @override
  int get hashCode => Object.hash(l, c, h);

  @override
  String toString() => 'Oklch($l, $c, $h)';
}

/// 分段点取 <=，即 0.04045 属于线性段（闭区间左段）。
const double _srgbBreak = 0.04045;

/// 逆变换的分段点用同一个常量推导，保证 c/12.92 在边界上精确往返。
const double _linearBreak = _srgbBreak / 12.92;

/// CSS Color 4 的矩阵系数只有 10 位小数，中性灰往返会带出 ~1e-8 的伪 C；
/// 因此 C ∈ [0, 1e-6]（闭区间）一律视作中性，h 规整为 0.0，绝不返回 NaN。
const double _neutralEps = 1e-6;

/// 色域判定容差（闭区间 [-_gamutTol, 1 + _gamutTol]）。
/// 用来吸收 OKLCH 往返在纯红等边缘色上 ~4e-7 的浮点噪声。
const double _gamutTol = 1e-6;

/// sRGB（闭区间 [0,1]）→ 线性光。
/// c <= 0.04045 走线性段（闭区间边界取 <=）；否则走幂段。
double srgbToLinear(double c) {
  if (c <= _srgbBreak) return c / 12.92;
  return math.pow((c + 0.055) / 1.055, 2.4).toDouble();
}

/// 线性光 → sRGB。分段点是 [_linearBreak]，边界取 <=（闭区间左段）。
/// 线性值可能稍超出 [0,1]（OKLCH 逆变换的中间结果），这里不裁剪。
double linearToSrgb(double c) {
  if (c <= _linearBreak) return 12.92 * c;
  return 1.055 * math.pow(c, 1.0 / 2.4).toDouble() - 0.055;
}

/// dart:math 没有 cbrt；用带符号的 pow 实现，负输入也可用（全实数闭区间）。
double _cbrt(double x) {
  if (x == 0.0) return 0.0;
  final double magnitude = math.pow(x.abs(), 1.0 / 3.0).toDouble();
  return x < 0.0 ? -magnitude : magnitude;
}

/// 把任意角度规整到 [0,360)：左端 0 闭、右端 360 开。
double _wrapHue(double h) {
  final double wrapped = h % 360.0;
  return wrapped < 0.0 ? wrapped + 360.0 : wrapped;
}

double _clamp01(double x) => x.clamp(0.0, 1.0).toDouble();

/// sRGB → OKLCH。CSS Color 4 Color conversion code 的 OKLab 矩阵（10 位系数）。
Oklch srgbToOklch(Srgb rgb) {
  final double r = srgbToLinear(rgb.r);
  final double g = srgbToLinear(rgb.g);
  final double b = srgbToLinear(rgb.b);

  final double l = 0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b;
  final double m = 0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b;
  final double s = 0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b;

  final double l_ = _cbrt(l);
  final double m_ = _cbrt(m);
  final double s_ = _cbrt(s);

  final double labL =
      0.2104542553 * l_ + 0.7936177850 * m_ - 0.0040720468 * s_;
  final double labA =
      1.9779984951 * l_ - 2.4285922050 * m_ + 0.4505937099 * s_;
  final double labB =
      0.0259040371 * l_ + 0.7827717662 * m_ - 0.8086757660 * s_;

  final double c = math.sqrt(labA * labA + labB * labB);
  if (c <= _neutralEps) {
    // 中性色：C 规整为 0，h 一律 0.0，避免 atan2(0,0)/矩阵噪声产生 NaN 或乱色相。
    return Oklch(labL, 0.0, 0.0);
  }
  return Oklch(labL, c, _wrapHue(math.atan2(labB, labA) * 180.0 / math.pi));
}

/// OKLCH → sRGB，CSS Color 4 的逆矩阵。
/// 这里**不裁剪**：超色域结果会带负值或 >1，交给 [gamutMapToSrgb] 处理。
Srgb oklchToSrgb(Oklch v) {
  final double c = v.c > 0.0 ? v.c : 0.0;
  // C == 0 时 h 无意义；若直接把 NaN/任意 h 送进 cos/sin，0*NaN 会污染结果。
  final double hDeg = c == 0.0 ? 0.0 : v.h;
  final double radians = hDeg * math.pi / 180.0;
  final double a = c * math.cos(radians);
  final double b = c * math.sin(radians);

  final double l_ = v.l + 0.3963377774 * a + 0.2158037573 * b;
  final double m_ = v.l - 0.1055613458 * a - 0.0638541728 * b;
  final double s_ = v.l - 0.0894841775 * a - 1.2914855480 * b;

  final double l = l_ * l_ * l_;
  final double m = m_ * m_ * m_;
  final double s = s_ * s_ * s_;

  return Srgb(
    4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s,
    -1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s,
    -0.0041960863 * l - 0.7034186147 * m + 1.7076147010 * s,
  );
}

/// 感知空间插值。t 先 clamp 到 [0,1]（闭区间）。
/// L 与 C 走普通线性插值；色相走短弧，且返回值规整到 [0,360)（左闭右开）。
Oklch lerpOklch(Oklch a, Oklch b, double t) {
  final double tc = _clamp01(t);
  final double l = a.l + (b.l - a.l) * tc;
  final double c = a.c + (b.c - a.c) * tc;
  // 与 lerpHueShortest 同一套短弧规则，不另起一套；这里只额外做取模。
  final double h = lerpHueShortest(a.h, b.h, tc);
  if (c <= _neutralEps) return Oklch(l, 0.0, 0.0);
  return Oklch(l, c, _wrapHue(h));
}

/// 色相短弧插值。t ∈ [0,1]（闭区间，内部 clamp）。
/// d = h2 - h1；d > 180 时减 360、d < -180 时加 360。
/// **恰好 d == ±180 时不调整**（两条弧等长，按规范取 d 原本的符号方向），
/// 所以 0°→180° 的中点是 90°，而不是另一条弧的 270°。
/// 返回**未取模**的 h（例如 350°→10° 的中点返回 360.0），是否 mod 360 由调用方决定。
double lerpHueShortest(double h1, double h2, double t) {
  final double tc = _clamp01(t);
  double d = h2 - h1;
  if (d > 180.0) d -= 360.0;
  if (d < -180.0) d += 360.0;
  return h1 + d * tc;
}

bool _inGamut(Srgb rgb) =>
    rgb.r >= -_gamutTol &&
    rgb.r <= 1.0 + _gamutTol &&
    rgb.g >= -_gamutTol &&
    rgb.g <= 1.0 + _gamutTol &&
    rgb.b >= -_gamutTol &&
    rgb.b <= 1.0 + _gamutTol;

Srgb _clipToGamut(Srgb rgb) =>
    Srgb(_clamp01(rgb.r), _clamp01(rgb.g), _clamp01(rgb.b));

/// 把超色域颜色拉回 sRGB：保持 L 与 h 不动，只在闭区间 C ∈ [0, 原C] 内二分。
/// 先判色域：在容差区间内就 0 次迭代直接返回；否则最多 maxIter 次。
/// eps 是 C 的收敛阈值：二分停止时区间宽度 (hi - lo) <= eps（闭区间）。
/// 返回 (结果, 实际用掉的迭代次数)。
({Srgb color, int iterations}) gamutMapToSrgb(
  Oklch v, {
  int maxIter = 24,
  double eps = 1e-4,
}) {
  final Srgb direct = oklchToSrgb(v);
  if (_inGamut(direct)) {
    return (color: _clipToGamut(direct), iterations: 0);
  }

  Srgb best = oklchToSrgb(Oklch(v.l, 0.0, 0.0));
  double lo = 0.0;
  double hi = v.c > 0.0 ? v.c : 0.0;
  int used = 0;
  while (used < maxIter && hi - lo > eps) {
    final double mid = (lo + hi) / 2.0;
    final Srgb candidate = oklchToSrgb(Oklch(v.l, mid, v.h));
    used += 1;
    if (_inGamut(candidate)) {
      lo = mid;
      best = candidate;
    } else {
      hi = mid;
    }
  }
  return (color: _clipToGamut(best), iterations: used);
}

/// 整条过渡：t ∈ [0,1]（闭区间，越界先 clamp）。
/// t <= 0 直接返回 from、t >= 1 直接返回 to（**逐分量精确相等**，不走转换链）；
/// 中间帧在 OKLCH 插值后做色域映射，保证落在 sRGB 闭区间 [0,1] 内。
Srgb lerpThemeColor(Srgb from, Srgb to, double t) {
  if (t <= 0.0) return from;
  if (t >= 1.0) return to;
  final Oklch a = srgbToOklch(from);
  final Oklch b = srgbToOklch(to);
  return gamutMapToSrgb(lerpOklch(a, b, t)).color;
}

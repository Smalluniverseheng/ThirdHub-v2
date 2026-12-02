// file: lib/core/theme/palette_vote.dart

import 'dart:math' as math;

/// 一个像素样本：颜色 + 该颜色的样本权重（降采样时按面积给的，默认 1）。
class PixelSample {
  const PixelSample(this.argb, {this.weight = 1.0});
  final int argb; // 0xAARRGGBB
  final double weight; // 权重，非法按 1.0
}

/// 量化档：low = 每通道 4 bit（4096 桶），high = 每通道 5 bit（32768 桶）。
enum QuantLevel { low, high }

class PaletteSpec {
  const PaletteSpec({
    this.level = QuantLevel.low,
    this.minSaturation = 0.18,
    this.lightWindowLow = 0.15,
    this.lightWindowHigh = 0.92,
    this.minContrast = 4.5,
    this.topK = 3,
  });
  final QuantLevel level;
  final double minSaturation;
  final double lightWindowLow;
  final double lightWindowHigh;
  final double minContrast;
  final int topK;
}

/// 一个候选色及其得分相关数据。
class PaletteCandidate {
  const PaletteCandidate({
    required this.argb,
    required this.weight,
    required this.share,
    required this.lightness,
    required this.saturation,
  });
  final int argb;
  final double weight;
  final double share; // weight / 参与投票的总权重
  final double lightness; // 相对亮度 0..1
  final double saturation;
}

/// 最终配色：卡片底色 + 其上文字色 + 强调色。
class CardPalette {
  const CardPalette({
    required this.background,
    required this.onBackground,
    required this.accent,
    required this.onAccent,
    required this.contrastBg,
    required this.contrastAccent,
    required this.tone,
    required this.fallback,
  });
  final int background;
  final int onBackground;
  final int accent;
  final int onAccent;
  final double contrastBg;
  final double contrastAccent;
  final bool fallback;
  final String tone; // 'light' | 'dark'
}

/// 内部计分结构：score 不暴露在 PaletteCandidate 上，仅在排序阶段使用。
class _Scored {
  const _Scored(
    this.argb,
    this.weight,
    this.saturation,
    this.lightness,
    this.score,
  );
  final int argb;
  final double weight;
  final double saturation;
  final double lightness;
  final double score;
}

class PaletteVote {
  PaletteVote({required this.spec});
  final PaletteSpec spec;

  /// 投票主流程：返回前 topK 个候选（已按得分降序），不足则短。
  List<PaletteCandidate> rank(List<PixelSample> samples) {
    // 单趟聚合：key -> 桶权重。同桶样本的量化值必然相同（key 由量化值决定），
    // 因此桶代表色只取决于 key，无需逐样本回扫。
    final buckets = <int, double>{};
    var total = 0.0;
    for (final s in samples) {
      final a = (s.argb >> 24) & 0xFF;
      if (a == 0) continue; // 全透明像素整条丢弃，不进分母
      var w = s.weight;
      if (!(w > 0) || !w.isFinite) w = 1.0; // 脏权重净化（NaN/0/负/inf -> 1.0）
      total += w;
      final key = bucketOf(s.argb);
      buckets[key] = (buckets[key] ?? 0.0) + w;
    }
    if (total <= 0 || buckets.isEmpty) return const <PaletteCandidate>[];

    final scored = <_Scored>[];
    buckets.forEach((key, w) {
      final r8 = _rep8((key >> 10) & 31);
      final g8 = _rep8((key >> 5) & 31);
      final b8 = _rep8(key & 31);
      final argb = 0xFF000000 | (r8 << 16) | (g8 << 8) | b8;

      var mx = r8 > g8 ? r8 : g8;
      if (b8 > mx) mx = b8;
      var mn = r8 < g8 ? r8 : g8;
      if (b8 < mn) mn = b8;
      final saturation = mx == 0 ? 0.0 : (mx - mn) / mx;
      final lightness = relativeLuminance(argb);

      // 门槛：灰（低饱和）与窗外（过暗/过亮）不投票，但权重已计入 total 分母。
      if (saturation < spec.minSaturation) return;
      if (lightness < spec.lightWindowLow) return;
      if (lightness > spec.lightWindowHigh) return;

      final score = w * (0.5 + saturation) * (1 - (lightness - 0.5).abs());
      scored.add(_Scored(argb, w, saturation, lightness, score));
    });

    // 三段 tie-break：score 降序 -> bucketWeight 降序 -> argb 升序。
    scored.sort((a, b) {
      if (a.score != b.score) return b.score.compareTo(a.score);
      if (a.weight != b.weight) return b.weight.compareTo(a.weight);
      return a.argb.compareTo(b.argb);
    });

    var k = spec.topK;
    if (k <= 0) k = 1;
    final out = <PaletteCandidate>[];
    for (final s in scored) {
      if (out.length >= k) break;
      out.add(PaletteCandidate(
        argb: s.argb,
        weight: s.weight,
        share: s.weight / total,
        lightness: s.lightness,
        saturation: s.saturation,
      ));
    }
    return out;
  }

  /// 决策主流程：给一张卡算配色。零样本时也必须返回合法方案。
  CardPalette decide(List<PixelSample> samples) {
    final ranked = rank(samples);
    var fallback = false;
    final int background;
    if (ranked.isEmpty) {
      background = 0xFF202124;
      fallback = true;
    } else {
      background = ranked[0].argb;
    }

    final onBackground = _onColor(background);

    // 强调色：rank 里第一条对比度达标且不是 background 本身的候选。
    int accent = onBackground;
    var found = false;
    for (final c in ranked) {
      if (c.argb == background) continue;
      if (contrastRatio(c.argb, background) >= spec.minContrast) {
        accent = c.argb;
        found = true;
        break;
      }
    }
    if (!found) {
      accent = onBackground; // 保证可读
      fallback = true;
    }
    final onAccent = _onColor(accent);

    return CardPalette(
      background: background,
      onBackground: onBackground,
      accent: accent,
      onAccent: onAccent,
      contrastBg: contrastRatio(onBackground, background),
      contrastAccent: contrastRatio(onAccent, accent),
      tone: relativeLuminance(background) >= 0.5 ? 'light' : 'dark',
      fallback: fallback,
    );
  }

  /// 单点查询：某个 argb 落在哪个桶（同桶的 key 相同）。
  /// 忽略 alpha。low 档 4 bit 左移 1 位当 5 bit 用，与 high 档 key 空间一致。
  int bucketOf(int argb) {
    final r = (argb >> 16) & 0xFF;
    final g = (argb >> 8) & 0xFF;
    final b = argb & 0xFF;
    final r5 = _q5(r);
    final g5 = _q5(g);
    final b5 = _q5(b);
    return (r5 << 10) | (g5 << 5) | b5;
  }

  int _q5(int c) =>
      spec.level == QuantLevel.low ? ((c >> 4) << 1) : (c >> 3);

  /// 5 bit 量化值回 8 bit：v*255/31 四舍五入。
  static int _rep8(int q5) => (q5 * 255 / 31).round();

  /// 黑/白二选一：对比度更高者；平票（>=）判给白。
  static int _onColor(int bg) {
    final cw = contrastRatio(0xFFFFFFFF, bg);
    final cb = contrastRatio(0xFF000000, bg);
    return cw >= cb ? 0xFFFFFFFF : 0xFF000000;
  }

  /// 相对亮度（WCAG 定义）。
  static double relativeLuminance(int argb) {
    final r = (argb >> 16) & 0xFF;
    final g = (argb >> 8) & 0xFF;
    final b = argb & 0xFF;
    return 0.2126 * _lin(r) + 0.7152 * _lin(g) + 0.0722 * _lin(b);
  }

  /// sRGB 反伽马：分段点 0.03928，指数 2.4。
  static double _lin(int c) {
    final s = c / 255.0;
    if (s <= 0.03928) return s / 12.92;
    return math.pow((s + 0.055) / 1.055, 2.4).toDouble();
  }

  /// 对比度（WCAG 定义，1..21）。浮点误差用夹取收敛到 [1.0, 21.0]。
  static double contrastRatio(int a, int b) {
    final l1 = relativeLuminance(a);
    final l2 = relativeLuminance(b);
    final hi = l1 > l2 ? l1 : l2;
    final lo = l1 > l2 ? l2 : l1;
    final r = (hi + 0.05) / (lo + 0.05);
    if (r < 1.0) return 1.0;
    if (r > 21.0) return 21.0;
    return r;
  }
}

// file: lib/core/media/waveform_peaks.dart

import 'dart:math' as math;

/// 一个分桶的统计结果。样本区间是 **[startSample, endSample)**（左闭右开）。
class PeakBin {
  const PeakBin({
    required this.min,
    required this.max,
    required this.rms,
    required this.startSample,
    required this.endSample,
  });

  /// 区间内最小样本值；空桶为 0.0。
  final double min;

  /// 区间内最大样本值；空桶为 0.0。
  final double max;

  /// sqrt(Σv² / count)；空桶为 0.0。
  final double rms;

  /// 起始样本下标（含）。
  final int startSample;

  /// 结束样本下标（不含）。
  final int endSample;

  /// 区间样本数，恒 >= 0。
  int get count => endSample - startSample;

  /// 包络高度：`max(|min|, max)`。峰值保持，绝不做正负抵消的平均。
  double get height {
    final double a = min < 0.0 ? -min : min;
    return a > max ? a : max;
  }

  @override
  String toString() =>
      'PeakBin([$startSample, $endSample) min=$min max=$max rms=$rms)';

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) {
      return true;
    }
    return other is PeakBin &&
        other.min == min &&
        other.max == max &&
        other.rms == rms &&
        other.startSample == startSample &&
        other.endSample == endSample;
  }

  @override
  int get hashCode => Object.hash(min, max, rms, startSample, endSample);
}

/// 波形构造参数。
class WaveformSpec {
  const WaveformSpec({
    this.binCount = 200,
    this.sampleRate = 44100,
    this.clampInput = true,
    this.quantizeLevels = 0,
  });

  /// 期望桶数；<= 0 时按 1 处理。
  final int binCount;

  /// 采样率；<= 0 时 durationMs 返 0。
  final int sampleRate;

  /// true = 超 [-1,1] 与非 finite 样本夹紧并计数；false = 原样参与统计。
  final bool clampInput;

  /// > 1 时表示输出档位数，供调用方量化使用。
  final int quantizeLevels;
}

/// 纯逻辑波形分桶器：吃归一化样本，吐 [PeakBin]。
///
/// 不依赖 Flutter / dart:io / 时钟，所有计算确定且单遍遍历。
class WaveformPeaks {
  WaveformPeaks({required this.spec, required this.samples});

  final WaveformSpec spec;
  final List<double> samples;

  /// 净化后的样本缓存（clampInput=false 时直接复用入参对象）。
  List<double>? _values;
  int _sanitized = 0;
  int _mismatch = 0;

  /// 桶数：`max(1, binCount)`。
  int get binTotal => math.max(1, spec.binCount);

  /// 被夹紧或非 finite 的样本数；clampInput=false 时恒 0。
  int get sanitizedSamples {
    _ensureValues();
    return _sanitized;
  }

  /// zoom 时检测到「传入 bins 的跨度 != samples.length」的次数，用于诊断。
  int get mismatchCount => _mismatch;

  /// 总时长（毫秒，向下取整）；sampleRate <= 0 返 0。
  int get durationMs {
    final int sr = spec.sampleRate;
    if (sr <= 0) {
      return 0;
    }
    return (samples.length * 1000) ~/ sr;
  }

  /// 净化必须发生在统计之前：NaN 参与比较恒为 false，会把 min/max 静默污染。
  void _ensureValues() {
    if (_values != null) {
      return;
    }
    final int n = samples.length;
    if (!spec.clampInput) {
      // 原样参与统计，不做拷贝，计数恒 0。
      _values = samples;
      _sanitized = 0;
      return;
    }
    final List<double> out = List<double>.filled(n, 0.0);
    int bad = 0;
    for (int i = 0; i < n; i++) {
      double v = samples[i];
      if (!v.isFinite) {
        v = 0.0;
        bad++;
      } else if (v > 1.0) {
        v = 1.0;
        bad++;
      } else if (v < -1.0) {
        v = -1.0;
        bad++;
      }
      out[i] = v;
    }
    _values = out;
    _sanitized = bad;
  }

  List<double> get _data {
    _ensureValues();
    return _values!;
  }

  /// 主流程：返回**恰好** `max(1, binCount)` 条，区间连续无缝。
  List<PeakBin> build() => _build(count: binTotal);

  /// 缩放重采样：按 `newCount` 重新切分区间，**从原始样本重算**统计量。
  ///
  /// 关键：绝不对已有 `rms` 取算术平均（会让能量整体变矮），也不去取子集
  /// `max` 的最大值（会漏掉区间内的真实极值）。
  List<PeakBin> zoom(List<PeakBin> bins, int newCount) {
    final int n = samples.length;
    if (bins.isNotEmpty) {
      final int span = bins.last.endSample - bins.first.startSample;
      if (span != n) {
        // 外部传了截断过的 bins：以新桶样本区间为准，不做换算。
        _mismatch++;
      }
    }
    return _build(count: newCount);
  }

  List<PeakBin> _build({required int count}) {
    final List<double> v = _data;
    final int n = v.length;
    final int bins = count < 1 ? 1 : count;
    final List<PeakBin> out = <PeakBin>[];
    for (int i = 0; i < bins; i++) {
      // 整数乘除、先乘后除：无缝且全覆盖，禁止 (i / bins * n).round()。
      final int start = i * n ~/ bins;
      final int end = (i + 1) * n ~/ bins;
      out.add(_statOver(v, start, end));
    }
    return out;
  }

  static PeakBin _statOver(List<double> v, int start, int end) {
    if (start >= end) {
      // 空桶：仍然要返回这一条，条数恒为 bins。
      return PeakBin(
        min: 0.0,
        max: 0.0,
        rms: 0.0,
        startSample: start,
        endSample: end,
      );
    }
    double lo = v[start];
    double hi = v[start];
    double sumSq = 0.0;
    for (int k = start; k < end; k++) {
      final double s = v[k];
      if (s < lo) {
        lo = s;
      }
      if (s > hi) {
        hi = s;
      }
      sumSq += s * s;
    }
    final int n = end - start;
    return PeakBin(
      min: lo,
      max: hi,
      rms: math.sqrt(sumSq / n),
      startSample: start,
      endSample: end,
    );
  }

  /// 样本下标 → 桶下标（越界夹到首/末桶）。
  int binAt(int sampleIndex) {
    final int n = samples.length;
    final int bins = binTotal;
    if (n == 0) {
      return 0;
    }
    if (sampleIndex <= 0) {
      return 0;
    }
    if (sampleIndex >= n) {
      return bins - 1;
    }
    int bucket = sampleIndex * bins ~/ n;
    // 规则 9 的公式在 n % bins != 0 时会与规则 3 的整数边界错位一格，
    // 这里保留公式作初值，再按「与边界互逆」的不变量修正（最多挪 1~2 步）。
    while (bucket + 1 < bins && (bucket + 1) * n ~/ bins <= sampleIndex) {
      bucket++;
    }
    while (bucket > 0 && bucket * n ~/ bins > sampleIndex) {
      bucket--;
    }
    if (bucket < 0) {
      bucket = 0;
    }
    if (bucket > bins - 1) {
      bucket = bins - 1;
    }
    return bucket;
  }

  /// 桶下标 → 起始时间（毫秒，向下取整）。
  int timeAtBin(int binIndex) {
    final int bins = binTotal;
    int idx = binIndex;
    if (idx < 0) {
      idx = 0;
    }
    if (idx > bins - 1) {
      idx = bins - 1;
    }
    final int start = idx * samples.length ~/ bins;
    final int sr = spec.sampleRate;
    final int div = sr > 0 ? sr : 1;
    return (start * 1000) ~/ div;
  }

  /// 进度 0..1 → 该处包络高度，线性插值并夹到 [0,1]。
  double envelopeAt(List<PeakBin> bins, double progress) {
    if (bins.isEmpty) {
      return 0.0;
    }
    if (!progress.isFinite) {
      return 0.0;
    }
    if (progress <= 0.0) {
      return _clampUnit(bins.first.height);
    }
    if (progress >= 1.0) {
      return _clampUnit(bins.last.height);
    }
    final double pos = progress * (bins.length - 1);
    final int lo = pos.floor();
    final double t = pos - lo;
    final int hi = lo + 1 < bins.length ? lo + 1 : bins.length - 1;
    final double h0 = bins[lo].height;
    final double h1 = bins[hi].height;
    return _clampUnit(h0 + (h1 - h0) * t);
  }

  /// 手写夹紧：num.clamp 会原样透传 NaN。
  static double _clampUnit(double x) {
    if (!(x >= 0.0)) {
      return 0.0;
    }
    if (x > 1.0) {
      return 1.0;
    }
    return x;
  }

  /// 量化到 `levels` 档（0..levels-1）。levels <= 1 返 0。
  int quantize(double value, int levels) {
    if (levels <= 1) {
      return 0;
    }
    if (!value.isFinite) {
      return 0;
    }
    double t = (value + 1.0) / 2.0;
    if (!(t >= 0.0)) {
      t = 0.0;
    }
    if (t > 1.0) {
      t = 1.0;
    }
    int q = (t * (levels - 1)).round();
    if (q < 0) {
      q = 0;
    }
    if (q > levels - 1) {
      q = levels - 1;
    }
    return q;
  }

  /// 峰值保持下采样：每 `factor` 个样本取绝对值最大者（保留符号），平票取先出现的。
  List<double> decimateByExtreme(int factor) {
    final int n = samples.length;
    if (factor <= 1) {
      // 必须返回新 List，不能把同一对象交出去。
      return List<double>.of(samples);
    }
    final List<double> out = <double>[];
    for (int start = 0; start < n; start += factor) {
      final int limit = start + factor;
      final int end = limit <= n ? limit : n;
      double best = samples[start];
      double bestAbs = best < 0.0 ? -best : best;
      for (int k = start + 1; k < end; k++) {
        final double v = samples[k];
        final double a = v < 0.0 ? -v : v;
        // 严格大于：平票保留先出现的那个。
        if (a > bestAbs) {
          best = v;
          bestAbs = a;
        }
      }
      out.add(best);
    }
    return out;
  }
}

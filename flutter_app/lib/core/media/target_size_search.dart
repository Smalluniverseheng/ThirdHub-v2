// file: lib/core/media/target_size_search.dart
//
// TH-101 目标体积压缩参数搜索：单调包络、二分质量、缩放回退。
//
// 问题本质：带噪声的单调搜索。体积对 quality 不严格单调（量化表跳变），
// 所以二分方向不能直接信最后一次实测，要先把实测点整理成单调包络，
// 再在包络上做方向判断；缩放尺寸是第二个可调维度（先降质量到下限，
// 仍不达标才降尺寸）。
//
// 纯逻辑：不做真实编码、不 import Flutter、不碰文件。仅依赖 dart:math。

import 'dart:math' as math;

/// 一次候选：质量 1..100、缩放百分比 1..100。
class EncodeParams {
  const EncodeParams({required this.quality, required this.scalePercent});

  final int quality;
  final int scalePercent;

  @override
  bool operator ==(Object other) =>
      other is EncodeParams &&
      other.quality == quality &&
      other.scalePercent == scalePercent;

  @override
  int get hashCode => Object.hash(quality, scalePercent);

  @override
  String toString() =>
      'EncodeParams(quality: $quality, scalePercent: $scalePercent)';
}

class SearchResult {
  const SearchResult({
    required this.params,
    required this.achievedBytes,
    required this.attempts,
    required this.reason,
    required this.trace,
  });

  /// 最终选择；无法达标时为 null。
  final EncodeParams? params;

  /// 该参数下的实测字节数；无法达标时为 -1；originalFits 时为原文件大小。
  final int achievedBytes;

  /// 实际调用回调次数（缓存命中不计）。
  final int attempts;

  /// 'ok' | 'originalFits' | 'unreachable' | 'invalidTarget'
  final String reason;

  /// 每次真实调用的 (params, bytes)，顺序即调用顺序，供 UI 画收敛曲线。
  /// 不变量：trace.length == attempts。
  final List<(EncodeParams, int)> trace;
}

class TargetSizeSearch {
  const TargetSizeSearch({
    this.minQuality = 45,
    this.startQuality = 90,
    this.qualityStep = 1,
    this.minScalePercent = 50,
    this.scaleStepPercent = 10,
    this.maxAttempts = 14,
    this.acceptRatio = 0.95, // 达到 target * acceptRatio 即可停（留 5% 余量）
  });

  final int minQuality;
  final int startQuality;
  final int qualityStep;
  final int minScalePercent;
  final int scaleStepPercent;
  final int maxAttempts;
  final double acceptRatio;

  /// [encode] 必须只依赖入参（纯函数语义），同一入参恒同结果。
  /// [originalBytes] 是原文件大小；[targetBytes] 是目标上限。
  SearchResult search({
    required int originalBytes,
    required int targetBytes,
    required int Function(EncodeParams) encode,
  }) {
    // ---- 规则 7：参数合法性夹紧 ----
    final int minQ = minQuality.clamp(1, 100);
    final int startQ = startQuality.clamp(minQ, 100);
    final int qStep = math.max(1, qualityStep);
    final int minScale = minScalePercent.clamp(1, 100);
    final int sStep = math.max(1, scaleStepPercent);
    final int budget = math.max(1, maxAttempts);
    // acceptRatio 夹到 (0, 1]：<=0 时视为一个极小正数（几乎不可能达标），
    // 保证语义是"达不了标"而不是除零或符号翻转。
    final double ratio = acceptRatio.clamp(1e-9, 1.0);

    final trace = <(EncodeParams, int)>[];

    // ---- 规则 1：无效目标，立即返回，绝不调用回调 ----
    if (targetBytes <= 0 || originalBytes <= 0) {
      return SearchResult(
        params: null,
        achievedBytes: -1,
        attempts: 0,
        reason: 'invalidTarget',
        trace: trace,
      );
    }

    final double limit = targetBytes * ratio;

    // ---- 规则 2：原图已达标，不重编 ----
    if (originalBytes <= limit) {
      return SearchResult(
        params: null,
        achievedBytes: originalBytes,
        attempts: 0,
        reason: 'originalFits',
        trace: trace,
      );
    }

    // ---- 规则 8、9：缓存 + 计数 ----
    final cache = <EncodeParams, int>{};
    var attempts = 0;

    int measure(int quality, int scale) {
      final p = EncodeParams(quality: quality, scalePercent: scale);
      final hit = cache[p];
      if (hit != null) {
        // 缓存命中：直接用旧值；不算一次真实调用，不重复计入 trace。
        return hit;
      }
      // 注意：这里**故意不捕获** encode 抛出的异常。
      // 回调由调用方提供且必须是纯函数；抛异常说明调用方实现有 bug，
      // 吞掉异常会让"搜索收敛"变得不可信，因此异常原样向上抛给调用方。
      final bytes = encode(p);
      cache[p] = bytes;
      attempts++;
      trace.add((p, bytes));
      return bytes;
    }

    SearchResult finish(EncodeParams? params, int achieved, String reason) {
      return SearchResult(
        params: params,
        achievedBytes: achieved,
        attempts: attempts,
        reason: reason,
        trace: trace,
      );
    }

    // ---- 规则 3 + 5：外层按尺度递减（阶段二），内层二分质量（阶段一） ----
    // maxAttempts 是全局预算：attempts 跨尺度累计。
    var scale = 100;
    while (scale >= minScale && attempts < budget) {
      // 每个尺度先从 startQuality 试起；达标立即返回该点。
      final probeBytes = measure(startQ, scale);
      if (probeBytes <= limit) {
        return finish(
          EncodeParams(quality: startQ, scalePercent: scale),
          probeBytes,
          'ok',
        );
      }

      // 本尺度的实测点 quality -> bytes，用于单调包络（规则 4）。
      final observed = <int, int>{startQ: probeBytes};

      // bestSoFar(q) = min{ bytes(p) : p.quality >= q }（本尺度内）。
      // 质量越低体积应越小；若实测违反（低质量反而更大），视为噪声，
      // 用更高质量处的更小实测值把包络校正回来。
      int envelopeMin(int q) {
        var best = 1 << 62; // +inf
        observed.forEach((oq, ob) {
          if (oq >= q && ob < best) best = ob;
        });
        return best;
      }

      var lo = minQ;
      var hi = _alignDown(startQ - qStep, qStep);
      int? bestQ;
      int? bestBytes;

      while (lo <= hi && attempts < budget) {
        var mid = _alignDown((lo + hi) ~/ 2, qStep);
        if (mid < lo) mid = lo;
        if (mid > hi) mid = hi;

        final bytes = measure(mid, scale);
        observed[mid] = bytes;

        // 接受候选点必须看实测值：保证返回时 bytes <= limit 恒成立。
        if (bytes <= limit && (bestQ == null || mid > bestQ)) {
          bestQ = mid;
          bestBytes = bytes;
        }

        // 方向判断用单调包络，不直接用最后一次实测（规则 4）：
        // 若 envelopeMin(mid) <= limit，说明 >= mid 已有实测达标点，
        // mid 处的超标读数视为噪声，应向上找更好的质量；
        // 反之 >= mid 的全部实测都超标，只能向下探更低质量。
        if (envelopeMin(mid) <= limit) {
          lo = mid + qStep;
        } else {
          hi = mid - qStep;
        }
      }

      // 二分结束（区间耗尽或预算耗尽）。若本尺度有实测达标点，
      // 返回其中的最高质量；否则等价于 bestAt(minQ) > limit——
      // "继续调低质量没有希望"（规则 4 的终止判定），进入下一个尺度。
      if (bestQ != null) {
        return finish(
          EncodeParams(quality: bestQ, scalePercent: scale),
          bestBytes!,
          'ok',
        );
      }

      scale -= sStep;
    }

    // ---- 规则 6：预算耗尽 / 所有尺度都失败 ----
    // trace 保留全部实测点，供 UI 解释"最好的也只到 X"。
    return finish(null, -1, 'unreachable');
  }

  /// 向下取整到 [step] 的倍数（Dart 的 % 对负数也返回非负，天然是 floor 语义）。
  static int _alignDown(int value, int step) => value - (value % step);
}

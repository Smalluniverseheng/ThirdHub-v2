// file: lib/core/pip/pip_config.dart

/// 求解器配置。
///
/// 构造时不校验（保持 `const` 可用），读取时统一走 [sanitized]：
/// 求解器内部只用安全副本，外部传脏值不会让整条链路炸掉。
class PipConfig {
  const PipConfig({
    this.minEdge = 120.0,
    this.maxAreaRatio = 0.4,
    this.margin = 8.0,
    this.snapDistance = 24.0,
    this.defaultCorner = 'bottomRight',
    this.allowedRatios = const <double>[16 / 9, 9 / 16, 4 / 3, 3 / 4],
  });

  /// 短边下限：宽与高都要 >= 该值（可用区装不下时让位给可用区）。
  final double minEdge;

  /// 面积上限比例：可用区面积 * 该值。
  final double maxAreaRatio;

  /// 小窗与可用区边缘的最小留白。
  final double margin;

  /// 距边 <= 该值则吸附。
  final double snapDistance;

  /// 初始摆放角。
  final String defaultCorner;

  /// 允许的比例列表（宽 / 高）。
  final List<double> allowedRatios;

  static const List<String> validCorners = <String>[
    'topLeft',
    'topRight',
    'bottomLeft',
    'bottomRight',
  ];

  static const List<double> fallbackRatios = <double>[
    16 / 9,
    9 / 16,
    4 / 3,
    3 / 4,
  ];

  static const String fallbackCorner = 'bottomRight';

  /// 安全副本：所有夹取手写 `if`，不用 `num.clamp`（NaN 会原样透传）。
  PipConfig get sanitized {
    double safeMinEdge = minEdge;
    if (!(safeMinEdge >= 1.0)) {
      safeMinEdge = 1.0;
    }

    double safeAreaRatio = maxAreaRatio;
    if (!(safeAreaRatio >= 0.05)) {
      safeAreaRatio = 0.05;
    }
    if (safeAreaRatio > 1.0) {
      safeAreaRatio = 1.0;
    }

    double safeMargin = margin;
    if (!(safeMargin >= 0.0)) {
      safeMargin = 0.0;
    }

    double safeSnap = snapDistance;
    if (!(safeSnap >= 0.0)) {
      safeSnap = 0.0;
    }

    String safeCorner = defaultCorner;
    bool cornerOk = false;
    for (final String c in validCorners) {
      if (c == safeCorner) {
        cornerOk = true;
        break;
      }
    }
    if (!cornerOk) {
      safeCorner = fallbackCorner;
    }

    final List<double> kept = <double>[];
    for (final double r in allowedRatios) {
      if (r.isFinite && r > 0.0) {
        kept.add(r);
      }
    }
    final List<double> safeRatios = kept.isEmpty
        ? fallbackRatios
        : List<double>.unmodifiable(kept);

    return PipConfig(
      minEdge: safeMinEdge,
      maxAreaRatio: safeAreaRatio,
      margin: safeMargin,
      snapDistance: safeSnap,
      defaultCorner: safeCorner,
      allowedRatios: safeRatios,
    );
  }

  @override
  String toString() => 'PipConfig(minEdge: $minEdge, '
      'maxAreaRatio: $maxAreaRatio, margin: $margin, '
      'snapDistance: $snapDistance, corner: $defaultCorner, '
      'ratios: $allowedRatios)';
}

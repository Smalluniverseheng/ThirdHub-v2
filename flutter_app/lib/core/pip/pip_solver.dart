// file: lib/core/pip/pip_solver.dart
import 'dart:math' as math;

import 'pip_config.dart';
import 'pip_geometry.dart';

/// 纯函数求解器：入参屏幕 / 内边距 / 比例 / 期望尺寸，出参最终矩形 + 夹取来源。
///
/// 三段严格的流水线，顺序不可交换：
/// 1) 尺寸定稿（面积 -> 最小边 -> 可用区硬上限）；
/// 2) 位置（按角或按中心锚点摆放，再夹进可用区）；
/// 3) 贴边吸附（平票取左 / 取上，水平先于垂直）。
///
/// 所有夹取一律手写 `if` 分支。`num.clamp` 遇 NaN 原样返回，
/// 一路送进 `Positioned` 就是红屏，所以这里一个 `clamp` 都不用。
class PipSolver {
  const PipSolver({this.config = const PipConfig()});

  final PipConfig config;

  static const String _modeFree = 'free';
  static const String _clampNone = 'none';
  static const String _clampArea = 'area';
  static const String _clampMinEdge = 'minEdge';
  static const String _clampSafeArea = 'safeArea';
  static const String _clampNoSpace = 'no-space';

  static const double _eps = 1e-9;

  /// 最近比例打分的平票容差：|ln| 值量级 1e-1，噪声 1e-16，1e-12 足够安全。
  static const double _nearestEps = 1e-12;
  static const double _defaultAspect = 16.0 / 9.0;

  static PipRect _noSpace() {
    return const PipRect(
      left: 0.0,
      top: 0.0,
      width: 0.0,
      height: 0.0,
      ratio: 0.0,
      ratioMode: 'free',
      snappedTo: null,
      clampedBy: 'no-space',
    );
  }

  /// 可用区（已扣 margin 与 insets）。宽或高 <= 0（含非有限）-> 全 0 矩形，不抛。
  PipRect availableArea({
    required PipSize screen,
    required PipInsets insets,
  }) {
    final PipConfig cfg = config.sanitized;
    final double left = insets.left + cfg.margin;
    final double top = insets.top + cfg.margin;
    final double width =
        screen.width - insets.left - insets.right - 2.0 * cfg.margin;
    final double height =
        screen.height - insets.top - insets.bottom - 2.0 * cfg.margin;

    if (!(width > 0.0) || !(height > 0.0) || !width.isFinite || !height.isFinite) {
      return _noSpace();
    }

    return PipRect(
      left: left.isFinite ? left : 0.0,
      top: top.isFinite ? top : 0.0,
      width: width,
      height: height,
      ratio: width / height,
      ratioMode: _modeFree,
      snappedTo: null,
      clampedBy: _clampNone,
    );
  }

  /// 主入口。
  ///
  /// [ratioMode] 为 null 表示 free（宽高独立）；非 null 时它是**比例数值**，
  /// 先归一到 [PipConfig.allowedRatios]（容差 1e-9），对不上取对数最近的，
  /// 归一后的值同时驱动尺寸与 `ratioMode` 标签，避免"报 16:9 但按别的比例算"。
  PipRect solve({
    required PipSize screen,
    required PipInsets insets,
    required double aspectRatio,
    required double desiredWidth,
    required double desiredHeight,
    double? ratioMode,
    bool anchorCenter = false,
    double anchorCenterX = 0.0,
    double anchorCenterY = 0.0,
  }) {
    final PipConfig cfg = config.sanitized;
    final PipRect avail = availableArea(screen: screen, insets: insets);
    if (avail.clampedBy == _clampNoSpace) {
      return _noSpace();
    }

    final double? rawMode = ratioMode;
    final bool isFree = rawMode == null;

    double aspect = _defaultAspect;
    String modeLabel = _modeFree;
    if (rawMode != null) {
      double q = rawMode;
      if (!q.isFinite || q <= 0.0) {
        q = _defaultAspect;
      } else {
        q = _snapToAllowed(q, cfg.allowedRatios);
      }
      aspect = q;
      modeLabel = _labelFor(q);
    } else {
      aspect = _safeAspect(aspectRatio);
    }

    final double areaMax = avail.width * avail.height * cfg.maxAreaRatio;
    final bool degraded =
        avail.width < cfg.minEdge || avail.height < cfg.minEdge;

    double w;
    double h;
    String clampedBy = _clampNone;

    if (isFree) {
      w = _positiveOr(desiredWidth, cfg.minEdge);
      h = _positiveOr(desiredHeight, cfg.minEdge);

      double loW = cfg.minEdge;
      double loH = cfg.minEdge;
      if (degraded) {
        if (avail.width < cfg.minEdge) {
          loW = avail.width;
        }
        if (avail.height < cfg.minEdge) {
          loH = avail.height;
        }
      }

      if (!(w >= loW)) {
        w = loW;
        clampedBy = _clampMinEdge;
      }
      if (w > avail.width) {
        w = avail.width;
        if (clampedBy == _clampNone && degraded) {
          clampedBy = _clampMinEdge;
        }
      }
      if (!(h >= loH)) {
        h = loH;
        if (clampedBy == _clampNone) {
          clampedBy = _clampMinEdge;
        }
      }
      if (h > avail.height) {
        h = avail.height;
        if (clampedBy == _clampNone && degraded) {
          clampedBy = _clampMinEdge;
        }
      }

      // 等比缩到面积内；降级（可用区已小于 minEdge）时跳过，否则会把窗口压到最小边以下。
      if (!degraded) {
        final double area = w * h;
        if (area > areaMax) {
          final double s = math.sqrt(areaMax / area);
          w = w * s;
          h = h * s;
          clampedBy = _clampArea;
        }
      }
    } else {
      final double capByWidth = avail.width;
      final double capByHeight = avail.height * aspect;
      final double maxW = capByWidth < capByHeight ? capByWidth : capByHeight;
      final double areaW = math.sqrt(areaMax * aspect);

      w = _positiveOr(desiredWidth, cfg.minEdge);

      if (degraded) {
        // minEdge 不得突破可用区：取可用区能容纳的最大宽度，最小边主动让位。
        w = maxW;
        clampedBy = _clampMinEdge;
      } else {
        if (areaW < w) {
          w = areaW;
          clampedBy = _clampArea;
        }
        if (w < cfg.minEdge) {
          if (areaW < cfg.minEdge) {
            // 面积把宽度压到最小边以下 —— 面积赢：宁可小一点，不要破边。
            w = areaW;
            clampedBy = _clampArea;
          } else {
            w = cfg.minEdge;
            if (clampedBy != _clampArea) {
              clampedBy = _clampMinEdge;
            }
          }
        }
        if (w > maxW) {
          w = maxW;
        }
      }
      h = w / aspect;
    }

    // 位置：尺寸定稿之后才算，先位置后尺寸会让右/下边溢出。
    double left;
    double top;
    if (anchorCenter) {
      left = anchorCenterX - w / 2.0;
      top = anchorCenterY - h / 2.0;
    } else {
      final String corner = cfg.defaultCorner;
      final bool leftSide = corner == 'topLeft' || corner == 'bottomLeft';
      final bool topSide = corner == 'topLeft' || corner == 'topRight';
      left = leftSide ? avail.left : avail.right - w;
      top = topSide ? avail.top : avail.bottom - h;
    }

    bool positionMoved = false;
    final double minLeft = avail.left;
    final double maxLeft = avail.right - w;
    final double minTop = avail.top;
    final double maxTop = avail.bottom - h;

    if (!(left >= minLeft)) {
      left = minLeft;
      positionMoved = true;
    }
    if (left > maxLeft) {
      left = maxLeft;
      positionMoved = true;
    }
    if (!(top >= minTop)) {
      top = minTop;
      positionMoved = true;
    }
    if (top > maxTop) {
      top = maxTop;
      positionMoved = true;
    }

    // 吸附：位置已合法后再判，水平先于垂直；平票取左 / 取上。
    String? snappedTo;
    final double dLeft = left - avail.left;
    final double dRight = avail.right - (left + w);
    final double dTop = top - avail.top;
    final double dBottom = avail.bottom - (top + h);

    if (dLeft <= cfg.snapDistance && dLeft <= dRight) {
      left = avail.left;
      snappedTo = 'left';
    } else if (dRight <= cfg.snapDistance) {
      left = avail.right - w;
      snappedTo = 'right';
    }

    if (dTop <= cfg.snapDistance && dTop <= dBottom) {
      top = avail.top;
      if (snappedTo == null) {
        snappedTo = 'top';
      }
    } else if (dBottom <= cfg.snapDistance) {
      top = avail.bottom - h;
      if (snappedTo == null) {
        snappedTo = 'bottom';
      }
    }

    if (clampedBy == _clampNone && positionMoved) {
      clampedBy = _clampSafeArea;
    }

    return PipRect(
      left: left,
      top: top,
      width: w,
      height: h,
      ratio: isFree ? (h > 0.0 ? w / h : 0.0) : aspect,
      ratioMode: modeLabel,
      snappedTo: snappedTo,
      clampedBy: clampedBy,
    );
  }

  /// 比例切换：以 current 中心为锚换比例，再夹位置回安全区。
  /// 宽度保持不变 —— 塞不进去只能挪，不能缩。
  PipRect changeRatio({
    required PipRect current,
    required double newAspectRatio,
    required PipSize screen,
    required PipInsets insets,
  }) {
    final PipConfig cfg = config.sanitized;
    double q = newAspectRatio;
    if (!q.isFinite || q <= 0.0) {
      q = _defaultAspect;
    } else {
      q = _snapToAllowed(q, cfg.allowedRatios);
    }

    final double w = _positiveOr(current.width, cfg.minEdge);

    return solve(
      screen: screen,
      insets: insets,
      aspectRatio: q,
      desiredWidth: w,
      desiredHeight: w / q,
      ratioMode: q,
      anchorCenter: true,
      anchorCenterX: current.centerX,
      anchorCenterY: current.centerY,
    );
  }

  /// 最近可用比例（按 |log(ratio / q)| 最小）；列表空 / 全非法返回 null。
  ///
  /// 注意这里读**原始** [PipConfig.allowedRatios]：调用方传空列表时应当拿到 null，
  /// 而不是被 sanitized 悄悄替换成默认四比例。
  double? nearestAllowedRatio(double ratio) {
    final double target =
        (ratio.isFinite && ratio > 0.0) ? ratio : _defaultAspect;
    return _nearestIn(config.allowedRatios, target);
  }

  static double? _nearestIn(List<double> allowed, double target) {
    double? best;
    double bestScore = double.infinity;
    for (final double a in allowed) {
      if (!a.isFinite || a <= 0.0) {
        continue;
      }
      final double score = math.log(target / a).abs();
      // 必须留容差：1.0 到 4/3 与 3/4 的 |ln| 数学上相等，浮点上差 1e-16，
      // 严格 `<` 会被这点噪声决定胜负，平票规则（取列表序靠前）就失效了。
      if (score < bestScore - _nearestEps) {
        bestScore = score;
        best = a;
      }
    }
    return best;
  }

  static double _snapToAllowed(double ratio, List<double> allowed) {
    for (final double a in allowed) {
      if ((ratio - a).abs() <= _eps) {
        return a;
      }
    }
    final double? nearest = _nearestIn(allowed, ratio);
    return nearest ?? ratio;
  }

  static double _safeAspect(double aspect) {
    if (aspect.isFinite && aspect > 0.0) {
      return aspect;
    }
    return _defaultAspect;
  }

  static double _positiveOr(double value, double fallback) {
    if (value.isFinite && value > 0.0) {
      return value;
    }
    return fallback;
  }

  static String _labelFor(double ratio) {
    if ((ratio - 16.0 / 9.0).abs() <= _eps) {
      return '16:9';
    }
    if ((ratio - 9.0 / 16.0).abs() <= _eps) {
      return '9:16';
    }
    if ((ratio - 4.0 / 3.0).abs() <= _eps) {
      return '4:3';
    }
    if ((ratio - 3.0 / 4.0).abs() <= _eps) {
      return '3:4';
    }
    return 'custom:${ratio.toStringAsFixed(4)}';
  }
}

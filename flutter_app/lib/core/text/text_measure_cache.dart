// file: lib/core/text/text_measure_cache.dart

import 'dart:collection';

/// 默认量化档位 8 逻辑像素：抹平亚像素抖动，又不至于把 720 与 728 并成同一档。
const double kDefaultWidthQuantum = 8;

/// 默认容量 256：长列表一屏几十格，足够覆盖数屏滚动历史。
const int kDefaultCapacity = 256;

/// 容量下限 1：容量传 0 时也必须能写进一项，否则缓存永远不可能命中。
const int kMinCapacity = 1;

/// 量一次的请求。全部字段参与缓存键（maxWidth 先经量化再入键）。
class MeasureRequest {
  final String text;
  final double maxWidth; // 布局给的可用宽度（逻辑像素）
  final double fontSize;
  final double heightFactor; // 行高倍数，例如 1.35
  final int maxLines; // 0 = 不限

  const MeasureRequest({
    required this.text,
    required this.maxWidth,
    required this.fontSize,
    required this.heightFactor,
    required this.maxLines,
  });

  @override
  bool operator ==(Object other) {
    return identical(this, other) ||
        (other is MeasureRequest &&
            other.text == text &&
            other.maxWidth == maxWidth &&
            other.fontSize == fontSize &&
            other.heightFactor == heightFactor &&
            other.maxLines == maxLines);
  }

  @override
  int get hashCode =>
      Object.hash(text, maxWidth, fontSize, heightFactor, maxLines);
}

/// 量出来的结果。全 final，因此可被多个调用方安全共享同一实例。
class MeasureResult {
  final double width; // 实际占用宽度（<= maxWidth）
  final double lineHeight; // 单行高度 = fontSize * heightFactor
  final int lineCount; // 实际行数（已被 maxLines 截断后的）
  final double totalHeight; // = lineCount * lineHeight
  final bool truncated; // 是否被 maxLines 截断

  const MeasureResult({
    required this.width,
    required this.lineHeight,
    required this.lineCount,
    required this.totalHeight,
    required this.truncated,
  });
}

/// 测量能力由外部注入；本层不认识 TextPainter，不 import flutter / dart:ui。
typedef MeasureFn = MeasureResult Function(MeasureRequest req);

/// 宽度→行高缓存。键 = 量化后的宽度 + 其余请求字段，值 = 不可变 MeasureResult。
class TextMeasureCache {
  final MeasureFn _measure;
  final double _widthQuantum;
  final int _capacity;
  final LinkedHashMap<MeasureRequest, MeasureResult> _entries =
      LinkedHashMap<MeasureRequest, MeasureResult>();

  int _recomputeCount = 0;
  int _hitCount = 0;

  TextMeasureCache({
    required MeasureFn measure,
    int capacity = kDefaultCapacity,
    double widthQuantum = kDefaultWidthQuantum,
  })  : _measure = measure,
        _capacity = capacity < kMinCapacity ? kMinCapacity : capacity,
        _widthQuantum = widthQuantum > 0 ? widthQuantum : kDefaultWidthQuantum;

  /// 向下取整到档位：宁可少量一次，不可每帧因亚像素差异重算。
  /// 720.0 与 720.4（q=8）都落到 720；负宽度原样返回，避免 floor 反向扩宽。
  double _quantizedWidth(double maxWidth) {
    if (maxWidth < 0 || _widthQuantum <= 0) return maxWidth;
    return (maxWidth / _widthQuantum).floor() * _widthQuantum;
  }

  /// 命中即返回同一实例：MeasureResult 全 final，拷贝只会制造 GC 压力，
  /// 且 identical 复用是显式契约——调用方可据此做对象身份比较。
  MeasureResult measureCached(MeasureRequest req) {
    final double bucket = _quantizedWidth(req.maxWidth);
    final MeasureRequest key = MeasureRequest(
      text: req.text,
      maxWidth: bucket,
      fontSize: req.fontSize,
      heightFactor: req.heightFactor,
      maxLines: req.maxLines,
    );

    // 先删后插 = 移到 LRU 队尾，最近使用的条目最后被淘汰。
    final MeasureResult? cached = _entries.remove(key);
    if (cached != null) {
      _entries[key] = cached;
      _hitCount++;
      return cached;
    }

    final MeasureResult measured = _measure(key);

    // 档位是向下取整的结果，可能与原始 maxWidth 不一致；注入的测量若按档位
    // 报宽，必须夹回原始上限，保证 width <= req.maxWidth。
    final double clamped = measured.width > req.maxWidth
        ? req.maxWidth
        : (measured.width < 0 ? 0.0 : measured.width);
    final MeasureResult stored = clamped == measured.width
        ? measured
        : MeasureResult(
            width: clamped,
            lineHeight: measured.lineHeight,
            lineCount: measured.lineCount,
            totalHeight: measured.totalHeight,
            truncated: measured.truncated,
          );

    _entries[key] = stored;
    while (_entries.length > _capacity) {
      _entries.remove(_entries.keys.first);
    }
    _recomputeCount++;
    return stored;
  }

  int get recomputeCount => _recomputeCount;
  int get hitCount => _hitCount;

  /// 分母为 0（全新缓存）时约定返回 0.0，绝不返回 NaN。
  double get hitRate {
    final int total = _hitCount + _recomputeCount;
    if (total == 0) return 0.0;
    return _hitCount / total;
  }

  /// 按请求清项，用于字号档位切换等批量失效。
  void invalidateWhere(bool Function(MeasureRequest) test) {
    final List<MeasureRequest> doomed = <MeasureRequest>[];
    for (final MeasureRequest key in _entries.keys) {
      if (test(key)) doomed.add(key);
    }
    for (final MeasureRequest key in doomed) {
      _entries.remove(key);
    }
  }

  /// clear() 视为一轮新生命周期：条目与计数器一起归零，便于分段统计每批滚动。
  void clear() {
    _entries.clear();
    _recomputeCount = 0;
    _hitCount = 0;
  }
}

/// 一帧逐行预算。最后一条允许超额完成，绝不把一条切成半条；
/// 超额只会把 remaining 钳到 0，因此只影响"下一次"调用。
class LineBudget {
  int _remaining;

  LineBudget({required int maxLinesPerFrame})
      : _remaining = maxLinesPerFrame < 0 ? 0 : maxLinesPerFrame;

  int get remaining => _remaining;

  bool tryConsume(int lines) {
    if (lines <= 0) return true;
    if (_remaining <= 0) return false;
    if (lines > _remaining) {
      _remaining = 0; // 超额不记负，钳 0
      return true;
    }
    _remaining -= lines;
    return true;
  }
}

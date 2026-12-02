// file: lib/core/theme/theme_transition.dart
import 'oklch_lerp.dart';

/// 一次主题过渡的驱动器。不碰 UI、不碰 Timer，时间由外部喂。
///
/// 时间用毫秒整数：elapsed ∈ [0,+∞)（闭区间起点，负 elapsed 规整为 0），
/// t ∈ [0,1]（闭区间），isDone 用 elapsed >= durationMs（闭区间边界）。
class ThemeTransition {
  ThemeTransition({
    required List<Srgb> fromColors,
    required List<Srgb> toColors,
    required int durationMs,
    this.minStepMs = 16,
  })  : _from = List<Srgb>.unmodifiable(fromColors),
        _to = List<Srgb>.unmodifiable(toColors),
        _durationMs = durationMs {
    // 构造时就挡住，release 也生效（不是 assert）。
    if (fromColors.length != toColors.length) {
      throw ArgumentError(
        'fromColors.length(${fromColors.length}) != toColors.length(${toColors.length})',
      );
    }
  }

  final List<Srgb> _from;
  final List<Srgb> _to;
  final int _durationMs;

  /// 颜色帧的最小推进步长（毫秒，闭区间 [1,+∞)；传 <=0 时内部按 1 处理）。
  final int minStepMs;

  int _startMs = 0;
  int _lastNowMs = 0;
  int? _cacheKey;
  List<Srgb>? _cache;

  int _elapsed() {
    final int e = _lastNowMs - _startMs;
    return e > 0 ? e : 0;
  }

  /// elapsed >= durationMs 即为完成（闭区间）；durationMs <= 0 时首帧就完成。
  bool get isDone => _elapsed() >= _durationMs;

  /// 进度 ∈ [0,1]（闭区间），isDone 时恒 1.0。
  double get progress {
    if (isDone) return 1.0;
    final int e = _elapsed();
    if (e <= 0) return 0.0;
    return (e / _durationMs).clamp(0.0, 1.0).toDouble();
  }

  /// 喂当前时刻（毫秒），返回这一帧该用的不可变颜色列表。
  ///
  /// 不修改内部数组，也不修改调用方传入的数组（构造时已做不可变拷贝）。
  /// 同一 ms 重复喂返回**同一实例**（identical）；同一 minStepMs 步内也复用该实例。
  List<Srgb> colorsAt(int nowMs) {
    _lastNowMs = nowMs;
    final int elapsed = nowMs - _startMs;
    final int step = minStepMs > 0 ? minStepMs : 1;

    // 缓存键：起步前 0；结束帧固定为 durationMs；中间按 step 向下量化。
    final int key;
    if (elapsed <= 0) {
      key = 0;
    } else if (_durationMs <= 0) {
      key = 0;
    } else if (elapsed >= _durationMs) {
      key = _durationMs;
    } else {
      key = (elapsed ~/ step) * step;
    }

    if (_cache != null && _cacheKey == key) return _cache!;

    final double t = _durationMs <= 0
        ? 1.0
        : (key <= 0
            ? 0.0
            : (key >= _durationMs ? 1.0 : key / _durationMs));

    final List<Srgb> frame = List<Srgb>.unmodifiable(
      List<Srgb>.generate(
        _from.length,
        (int i) => lerpThemeColor(_from[i], _to[i], t),
        growable: false,
      ),
    );
    _cache = frame;
    _cacheKey = key;
    return frame;
  }

  /// 重置起点为 [nowMs]，同时清掉颜色帧缓存。
  /// 列表长度不一致时抛 ArgumentError（构造时已校验，这里做防御性复核）。
  void reset(int nowMs) {
    if (_from.length != _to.length) {
      throw ArgumentError('fromColors/toColors 长度不一致');
    }
    _startMs = nowMs;
    _lastNowMs = nowMs;
    _cache = null;
    _cacheKey = null;
  }
}

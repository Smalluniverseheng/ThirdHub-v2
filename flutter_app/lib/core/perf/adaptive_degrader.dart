// file: lib/core/perf/adaptive_degrader.dart

import 'device_tier.dart';

/// 单帧输入后给出的建议动作。
enum TierAction { none, drop, raise }

/// 阈值配置。降档阈值与升档阈值必须不同，两者之间的区间是死区（滞回）。
class AdaptiveDegraderConfig {
  const AdaptiveDegraderConfig({
    this.dropFrameTimeMs = 20.0,
    this.raiseFrameTimeMs = 8.0,
    this.framesToDrop = 5,
    this.framesToRaise = 90,
    this.cooldownMs = 3000,
  });

  /// 超过它算「超预算」。
  final double dropFrameTimeMs;

  /// 低于它算「安静」。刻意取 8ms（比半预算 10ms 更严），留出余量。
  final double raiseFrameTimeMs;

  /// 连续多少帧超预算才降档。
  final int framesToDrop;

  /// 连续多少帧安静才升档。
  final int framesToRaise;

  /// 一次调整之后的最小间隔（冷却）。
  final int cooldownMs;
}

/// 运行时自适应降级器：逐帧喂 [Duration]，返回建议动作。
/// 所有时间来源由 [nowMs] 注入，测试不依赖真实时钟。
class AdaptiveDegrader {
  AdaptiveDegrader({
    required this.initialTier,
    required int Function() nowMs,
    AdaptiveDegraderConfig config = const AdaptiveDegraderConfig(),
  })  : _nowMs = nowMs,
        _dropFrameTimeMs =
            config.dropFrameTimeMs > 0 ? config.dropFrameTimeMs : 20.0,
        _raiseFrameTimeMs = _clampRaise(
          config.raiseFrameTimeMs,
          config.dropFrameTimeMs > 0 ? config.dropFrameTimeMs : 20.0,
        ),
        _framesToDrop = config.framesToDrop > 0 ? config.framesToDrop : 1,
        _framesToRaise = config.framesToRaise > 0 ? config.framesToRaise : 1,
        _cooldownMs = config.cooldownMs > 0 ? config.cooldownMs : 0,
        _currentTier = initialTier;

  /// 起点档位，也是升档的天花板。
  final DeviceTier initialTier;

  final int Function() _nowMs;
  final double _dropFrameTimeMs;
  final double _raiseFrameTimeMs;
  final int _framesToDrop;
  final int _framesToRaise;
  final int _cooldownMs;

  DeviceTier _currentTier;
  int _overStreak = 0;
  int _underStreak = 0;
  int? _lastDropAtMs;
  int? _lastChangeAtMs;
  int _lastNowMs = 0;

  DeviceTier get currentTier => _currentTier;

  /// 当前是否已在地板（low），不会更差。
  bool get isAtFloor => _currentTier == DeviceTier.low;

  int get overBudgetStreak => _overStreak;
  int get underBudgetStreak => _underStreak;

  /// 喂一帧。非法帧（<=0）直接忽略，不推进任何计数。
  TierAction onFrame(Duration frameTime) {
    final int micros = frameTime.inMicroseconds;
    if (micros <= 0) {
      return TierAction.none;
    }
    final double frameMs = micros / 1000.0;
    final int now = _safeNow();

    if (frameMs > _dropFrameTimeMs) {
      _overStreak = _overStreak + 1;
      _underStreak = 0;
    } else if (frameMs < _raiseFrameTimeMs) {
      _underStreak = _underStreak + 1;
      _overStreak = 0;
    } else {
      // 死区：8ms ~ 20ms 之间两边都不计数，避免边界附近抖动。
      _overStreak = 0;
      _underStreak = 0;
    }

    if (_overStreak >= _framesToDrop &&
        _currentTier.index > 0 &&
        _dropAllowed(now)) {
      _currentTier = DeviceTier.values[_currentTier.index - 1];
      _overStreak = 0;
      _underStreak = 0;
      _lastDropAtMs = now;
      _lastChangeAtMs = now;
      return TierAction.drop;
    }

    if (_underStreak >= _framesToRaise &&
        _currentTier.index < initialTier.index &&
        _raiseAllowed(now)) {
      _currentTier = DeviceTier.values[_currentTier.index + 1];
      _overStreak = 0;
      _underStreak = 0;
      _lastChangeAtMs = now;
      return TierAction.raise;
    }

    return TierAction.none;
  }

  /// 回到初始档位并清空计数（例如页面重建时调用）。
  void reset() {
    _currentTier = initialTier;
    _overStreak = 0;
    _underStreak = 0;
    _lastDropAtMs = null;
    _lastChangeAtMs = null;
  }

  /// 读时钟并保证单调不减；时钟回拨按「时间没走」处理。
  int _safeNow() {
    final int value = _nowMs();
    if (value < _lastNowMs) {
      return _lastNowMs;
    }
    _lastNowMs = value;
    return value;
  }

  bool _dropAllowed(int now) {
    final int? last = _lastDropAtMs;
    if (last == null) {
      return true;
    }
    if (now < last) {
      return false;
    }
    return (now - last) >= _cooldownMs;
  }

  bool _raiseAllowed(int now) {
    final int? last = _lastChangeAtMs;
    if (last == null) {
      return true;
    }
    if (now < last) {
      return false;
    }
    return (now - last) >= _cooldownMs;
  }

  /// 保证升阈值严格小于降阈值；配错时退化为降阈值的 50%，死区依然存在。
  static double _clampRaise(double raiseMs, double dropMs) {
    final double candidate = raiseMs > 0 ? raiseMs : dropMs * 0.4;
    return candidate < dropMs ? candidate : dropMs * 0.5;
  }
}

        ramMb: 2048,
        cpuCores: 4,
        refreshHz: 60,
        isLowRamDevice: true,
        sdkInt: 29,
      );
      expect(classify(flagship), DeviceTier.high);
      expect(classify(entry), DeviceTier.low);
    });

    test('thumbEdge 是 2 的幂且夹在 [64,1024]', () {
      expect(thumbEdgeFor(dpr: 0, viewportWidth: 0), 64);
      expect(thumbEdgeFor(dpr: 3, viewportWidth: 180), 1024);
      final int edge = thumbEdgeFor(dpr: 2.75, viewportWidth: 160);
      expect(edge, 512);
      expect(edge & (edge - 1), 0);
      expect(cacheBudgetMbFor(DeviceTier.low, 100), 16, reason: '下限 16MB');
      expect(cacheBudgetMbFor(DeviceTier.high, 8192), 512);
    });
  });
}

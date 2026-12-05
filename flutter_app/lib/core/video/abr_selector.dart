// file: lib/core/video/abr_selector.dart

/// 一档码率。
class BitrateRung {
  const BitrateRung({
    required this.id,
    required this.bitsPerSecond,
    required this.width,
    required this.height,
  });

  final String id;
  final int bitsPerSecond;
  final int width;
  final int height;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is BitrateRung &&
          other.id == id &&
          other.bitsPerSecond == bitsPerSecond &&
          other.width == width &&
          other.height == height);

  @override
  int get hashCode => Object.hash(id, bitsPerSecond, width, height);
}

/// 一次分片下载的实测样本；只允许"完整下载完"的样本进来。
class Sample {
  const Sample({
    required this.bytes,
    required this.startMs,
    required this.endMs,
    required this.rungId,
  });

  final int bytes;
  final int startMs;
  final int endMs;
  final String rungId;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is Sample &&
          other.bytes == bytes &&
          other.startMs == startMs &&
          other.endMs == endMs &&
          other.rungId == rungId);

  @override
  int get hashCode => Object.hash(bytes, startMs, endMs, rungId);
}

/// 选流决策：只描述"为什么这么选"，不直接执行切换。
class AbrDecision {
  const AbrDecision({
    required this.rung,
    required this.reason,
    required this.estimateBps,
    required this.bufferMs,
  });

  final BitrateRung rung;
  final AbrReason reason;
  final int estimateBps;
  final int bufferMs;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is AbrDecision &&
          other.rung == rung &&
          other.reason == reason &&
          other.estimateBps == estimateBps &&
          other.bufferMs == bufferMs);

  @override
  int get hashCode => Object.hash(rung, reason, estimateBps, bufferMs);
}

enum AbrReason {
  initialSafe, // 无样本，按起步保守档
  startupRecover, // 冷启动后第一次升档（比常规更慢）
  upgrade, // 常规升档
  downgrade, // 常规降档（吞吐不够）
  bufferGuard, // 缓冲吃紧，强制降档
  hold, // 不动
  cooldown, // 想切但冷却未到
  panic, // 连续失败/吞吐骤降，直落最低档
}

class AbrSelector {
  AbrSelector({
    required List<BitrateRung> rungs, // 必须按码率升序；构造时校验，非法就 assert
    this.windowSamples = 5,
    this.minSamplesForEstimate = 2,
    this.bufferLowMs = 4000,
    this.bufferCriticalMs = 1500,
    this.upgradeMargin = 0.25,
    this.downgradeMargin = 0.10,
    this.upCooldownMs = 8000,
    this.downCooldownMs = 2000,
    this.maxUpgradeSteps = 1,
    this.startupWarmupSamples = 3,
  })  : _rungs = List<BitrateRung>.unmodifiable(rungs),
        _knownIds = rungs.map((BitrateRung r) => r.id).toSet() {
    assert(() {
      if (_rungs.isEmpty) return false;
      for (var i = 0; i < _rungs.length; i++) {
        if (_rungs[i].bitsPerSecond <= 0) return false;
        if (i > 0 && _rungs[i].bitsPerSecond <= _rungs[i - 1].bitsPerSecond) {
          return false;
        }
      }
      return true;
    }(), 'rungs must be non-empty and strictly ascending by positive bitsPerSecond');
    assert(windowSamples > 0);
    assert(minSamplesForEstimate > 0 && minSamplesForEstimate <= windowSamples);
    assert(bufferLowMs >= bufferCriticalMs && bufferCriticalMs >= 0);
    assert(upgradeMargin >= 0 && downgradeMargin >= 0);
    assert(upCooldownMs >= 0 && downCooldownMs >= 0);
    assert(maxUpgradeSteps >= 1);
    assert(startupWarmupSamples >= 0);
  }

  final List<BitrateRung> _rungs;
  final Set<String> _knownIds;

  final int windowSamples;
  final int minSamplesForEstimate;
  final int bufferLowMs;
  final int bufferCriticalMs;
  final double upgradeMargin;
  final double downgradeMargin;
  final int upCooldownMs;
  final int downCooldownMs;
  final int maxUpgradeSteps;
  final int startupWarmupSamples;

  final List<Sample> _samples = <Sample>[];
  int _acceptedCount = 0;
  int? _lastAcceptedEndMs;
  int _currentIndex = 0;
  int? _lastUpgradeMs;
  int? _lastDowngradeMs;
  int _consecutiveLowCount = 0;

  int _upgradeCount = 0;
  int _downgradeCount = 0;
  int _cooldownHitCount = 0;
  int _panicCount = 0;
  int _rejectedSampleCount = 0;

  /// 当前档位（构造后 = 起步档）。
  BitrateRung get currentRung => _rungs[_currentIndex];

  /// 最近的吞吐估计（bit/s）；样本不足时返回 0。
  int get estimateBps {
    if (_samples.length < minSamplesForEstimate) return 0;
    return _weightedEstimate(_samples);
  }

  /// 诊断计数。
  int get upgradeCount => _upgradeCount;
  int get downgradeCount => _downgradeCount;
  int get cooldownHitCount => _cooldownHitCount;
  int get panicCount => _panicCount;
  int get rejectedSampleCount => _rejectedSampleCount;

  /// 主入口：喂一个**完整下载完毕**的样本 + 当前缓冲，返回决策。
  AbrDecision onSample(Sample sample, {required int bufferMs, required int nowMs}) {
    if (!_isAcceptable(sample)) {
      _rejectedSampleCount++;
      return _decideWithoutSample(bufferMs: bufferMs, nowMs: nowMs);
    }

    _samples.add(sample);
    if (_samples.length > windowSamples) {
      _samples.removeAt(0);
    }
    _lastAcceptedEndMs = sample.endMs;
    _acceptedCount++;

    final int estimate = estimateBps;
    if (estimate > 0 && estimate < _rungs.first.bitsPerSecond) {
      _consecutiveLowCount++;
    } else {
      _consecutiveLowCount = 0;
    }

    return _decide(bufferMs: bufferMs, nowMs: nowMs, estimate: estimate);
  }

  /// 缓冲变了但没有新样本时也要问一次（bufferGuard 必须在无样本时也生效）。
  AbrDecision reevaluate({required int bufferMs, required int nowMs}) {
    return _decideWithoutSample(bufferMs: bufferMs, nowMs: nowMs);
  }

  // 总字节 / 总耗时：持续时间加权，绝不逐样本算 bps 再平均。
  int _weightedEstimate(List<Sample> samples) {
    int totalBits = 0;
    int totalMs = 0;
    for (final Sample sample in samples) {
      totalBits += sample.bytes * 8;
      totalMs += sample.endMs - sample.startMs;
    }
    if (totalMs <= 0) return 0;
    return totalBits * 1000 ~/ totalMs;
  }

  // 脏样本全部丢弃并计数，不排序、不抛异常。
  bool _isAcceptable(Sample sample) {
    if (sample.bytes <= 0) return false;
    if (sample.endMs <= sample.startMs) return false;
    if (!_knownIds.contains(sample.rungId)) return false;
    final int? last = _lastAcceptedEndMs;
    if (last != null && sample.endMs < last) return false;
    return true;
  }

  // 无新样本时只跑缓冲闸门；吞吐不足以单独触发切档。
  AbrDecision _decideWithoutSample({required int bufferMs, required int nowMs}) {
    final int estimate = estimateBps;
    if (bufferMs < bufferCriticalMs) {
      return _forceToLowest(
        reason: AbrReason.bufferGuard,
        bufferMs: bufferMs,
        estimate: estimate,
        nowMs: nowMs,
        countPanic: false,
      );
    }
    if (bufferMs < bufferLowMs &&
        estimate > 0 &&
        estimate <= currentRung.bitsPerSecond * (1 - downgradeMargin)) {
      final int targetIndex = _downgradeTarget(estimate);
      if (targetIndex < _currentIndex) {
        return _applyDowngrade(
          targetIndex: targetIndex,
          reason: AbrReason.bufferGuard,
          bufferMs: bufferMs,
          estimate: estimate,
          nowMs: nowMs,
        );
      }
    }
    return _hold(bufferMs: bufferMs, estimate: estimate);
  }

  AbrDecision _decide({
    required int bufferMs,
    required int nowMs,
    required int estimate,
  }) {
    // 闸门顺序固定：critical 缓冲 > panic > low 缓冲 > 吞吐。
    if (bufferMs < bufferCriticalMs) {
      return _forceToLowest(
        reason: AbrReason.bufferGuard,
        bufferMs: bufferMs,
        estimate: estimate,
        nowMs: nowMs,
        countPanic: false,
      );
    }

    if (_consecutiveLowCount >= 3) {
      _consecutiveLowCount = 0;
      return _forceToLowest(
        reason: AbrReason.panic,
        bufferMs: bufferMs,
        estimate: estimate,
        nowMs: nowMs,
        countPanic: true,
      );
    }

    if (estimate <= 0) {
      return _hold(
        bufferMs: bufferMs,
        estimate: estimate,
        reason: _samples.isEmpty ? AbrReason.initialSafe : AbrReason.hold,
      );
    }

    final bool tooLow = estimate <= currentRung.bitsPerSecond * (1 - downgradeMargin);

    // 缓冲低：只降不升；救命降档绕过降档冷却。
    if (bufferMs < bufferLowMs) {
      if (tooLow) {
        final int targetIndex = _downgradeTarget(estimate);
        if (targetIndex < _currentIndex) {
          return _applyDowngrade(
            targetIndex: targetIndex,
            reason: AbrReason.bufferGuard,
            bufferMs: bufferMs,
            estimate: estimate,
            nowMs: nowMs,
          );
        }
      }
      return _hold(bufferMs: bufferMs, estimate: estimate);
    }

    // 常规降档：先自救，滞回带过滤噪声。
    if (tooLow) {
      final int targetIndex = _downgradeTarget(estimate);
      if (targetIndex < _currentIndex) {
        if (_cooldownBlocked(up: false, nowMs: nowMs)) {
          return _cooldown(bufferMs: bufferMs, estimate: estimate);
        }
        return _applyDowngrade(
          targetIndex: targetIndex,
          reason: AbrReason.downgrade,
          bufferMs: bufferMs,
          estimate: estimate,
          nowMs: nowMs,
        );
      }
      return _hold(bufferMs: bufferMs, estimate: estimate);
    }

    // 常规升档：目标取满足判据的最高档，再按步数上限截断。
    int targetIndex = _currentIndex;
    for (var i = _currentIndex + 1; i < _rungs.length; i++) {
      if (estimate >= _rungs[i].bitsPerSecond * (1 + upgradeMargin)) {
        targetIndex = i;
      }
    }
    if (targetIndex <= _currentIndex) {
      return _hold(bufferMs: bufferMs, estimate: estimate);
    }

    final bool warmingUp = _acceptedCount <= startupWarmupSamples;
    final double margin = warmingUp ? upgradeMargin * 2 : upgradeMargin;
    final int maxSteps = warmingUp ? 1 : maxUpgradeSteps;
    if (targetIndex > _currentIndex + maxSteps) {
      targetIndex = _currentIndex + maxSteps;
    }
    if (estimate < _rungs[targetIndex].bitsPerSecond * (1 + margin)) {
      return _hold(bufferMs: bufferMs, estimate: estimate);
    }
    if (_cooldownBlocked(up: true, nowMs: nowMs)) {
      return _cooldown(bufferMs: bufferMs, estimate: estimate);
    }
    return _applyUpgrade(
      targetIndex: targetIndex,
      reason: warmingUp ? AbrReason.startupRecover : AbrReason.upgrade,
      bufferMs: bufferMs,
      estimate: estimate,
      nowMs: nowMs,
    );
  }

  // 留 15% 余量：取 bits*0.85 <= estimate 的最高档；极端低吞吐时兜底为最低档。
  int _downgradeTarget(int estimate) {
    var best = 0;
    for (var i = 0; i < _currentIndex; i++) {
      if (_rungs[i].bitsPerSecond * 85 <= estimate * 100) {
        best = i;
      }
    }
    return best;
  }

  // 升降冷却各用各的起点；时钟回拨视为冷却未到并把起点拉回 nowMs。
  bool _cooldownBlocked({required bool up, required int nowMs}) {
    final int? last = up ? _lastUpgradeMs : _lastDowngradeMs;
    if (last == null) return false;
    if (nowMs < last) {
      if (up) {
        _lastUpgradeMs = nowMs;
      } else {
        _lastDowngradeMs = nowMs;
      }
      return true;
    }
    return nowMs - last < (up ? upCooldownMs : downCooldownMs);
  }

  AbrDecision _hold({
    required int bufferMs,
    required int estimate,
    AbrReason reason = AbrReason.hold,
  }) {
    return AbrDecision(
      rung: currentRung,
      reason: reason,
      estimateBps: estimate,
      bufferMs: bufferMs,
    );
  }

  AbrDecision _cooldown({required int bufferMs, required int estimate}) {
    _cooldownHitCount++;
    return _hold(bufferMs: bufferMs, estimate: estimate, reason: AbrReason.cooldown);
  }

  AbrDecision _applyUpgrade({
    required int targetIndex,
    required AbrReason reason,
    required int bufferMs,
    required int estimate,
    required int nowMs,
  }) {
    _currentIndex = targetIndex;
    _lastUpgradeMs = nowMs;
    _upgradeCount++;
    return AbrDecision(
      rung: currentRung,
      reason: reason,
      estimateBps: estimate,
      bufferMs: bufferMs,
    );
  }

  AbrDecision _applyDowngrade({
    required int targetIndex,
    required AbrReason reason,
    required int bufferMs,
    required int estimate,
    required int nowMs,
  }) {
    _currentIndex = targetIndex;
    _lastDowngradeMs = nowMs;
    _downgradeCount++;
    return AbrDecision(
      rung: currentRung,
      reason: reason,
      estimateBps: estimate,
      bufferMs: bufferMs,
    );
  }

  AbrDecision _forceToLowest({
    required AbrReason reason,
    required int bufferMs,
    required int estimate,
    required int nowMs,
    required bool countPanic,
  }) {
    if (countPanic) _panicCount++;
    if (_currentIndex > 0) {
      _currentIndex = 0;
      _lastDowngradeMs = nowMs;
      _downgradeCount++;
    }
    return AbrDecision(
      rung: currentRung,
      reason: reason,
      estimateBps: estimate,
      bufferMs: bufferMs,
    );
  }
}

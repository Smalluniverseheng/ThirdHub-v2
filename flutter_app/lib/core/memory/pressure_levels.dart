// file: lib/core/memory/pressure_levels.dart

import 'trim_plan.dart' show TrimAction;

/// 原始信号（模拟 Android onTrimMemory 的常用几档 + 自定义）。
enum RawPressure {
  normal, // 充足
  runningLow, // 一般偏低
  runningCritical,
  background,
  uiHidden,
  complete, // 系统要求尽快释放（可能有杀进程风险）
  unknown,
}

/// 聚合后的降级等级，越高越激进。
enum TrimLevel { none, gentle, moderate, aggressive, emergency }

class PressureInput {
  const PressureInput({
    required this.raw,
    required this.usedBytes,
    required this.budgetBytes,
    required this.nowMs,
    this.lastLevelSinceMs,
    this.samplesInWindow = 1, // 最近窗口内同向信号数量（抖动检测用）
  });

  final RawPressure raw;
  final int usedBytes;
  final int budgetBytes;
  final int nowMs;
  final int? lastLevelSinceMs;
  final int samplesInWindow;
}

class PressurePolicy {
  const PressurePolicy({
    this.gentleRatio = 0.80, // used/budget 超过它 → 至少 gentle
    this.moderateRatio = 0.90,
    this.aggressiveRatio = 0.97,
    this.dwellMs = 2000, // 升档前必须在同一档观察这么久
    this.recoverDwellMs = 8000, // 降档（恢复）滞后
    this.recoverRatio = 0.65, // 低于它才考虑恢复
    this.cooldownMs = 3000, // 两次变档之间的最小间隔
    this.targetRatioAfterTrim = 0.60,
  });

  final double gentleRatio;
  final double moderateRatio;
  final double aggressiveRatio;
  final int dwellMs;
  final int recoverDwellMs;
  final double recoverRatio;
  final int cooldownMs;
  final double targetRatioAfterTrim;
}

class PressureDecision {
  const PressureDecision({
    required this.level,
    required this.previousLevel,
    required this.changed,
    required this.reason, // 'ratio' | 'signal' | 'dwell' | 'cooldown' | 'recover' | 'unknown-signal'
    required this.targetBytes, // 本次希望降到的用量（0 表示不需要动作）
    required this.bytesToRelease, // max(0, used - targetBytes)
  });

  final TrimLevel level;
  final TrimLevel previousLevel;
  final bool changed;
  final String reason;
  final int targetBytes;
  final int bytesToRelease;

  @override
  String toString() =>
      'PressureDecision(level: $level, previous: $previousLevel, '
      'changed: $changed, reason: $reason, target: $targetBytes, '
      'release: $bytesToRelease)';
}

class PressureState {
  const PressureState({
    required this.level,
    required this.sinceMs,
    required this.lastChangeMs,
    required this.pendingSinceMs,
  });

  final TrimLevel level;
  final int sinceMs;
  final int lastChangeMs;
  final int? pendingSinceMs; // 待升档的起始时间（同档观察窗口）

  /// "从未发生过"的哨兵时间，避免用 0 当纪元导致首个 nowMs 被冷却误拦。
  static const int neverMs = -1000000000000;

  static const PressureState initial = PressureState(
    level: TrimLevel.none,
    sinceMs: neverMs,
    lastChangeMs: neverMs,
    pendingSinceMs: null,
  );

  @override
  String toString() => 'PressureState(level: $level, since: $sinceMs, '
      'lastChange: $lastChangeMs, pending: $pendingSinceMs)';
}

class PressureStep {
  const PressureStep({required this.decision, required this.next});

  final PressureDecision decision;
  final PressureState next;
}

class PressureArbiter {
  PressureArbiter({required this.policy});

  final PressurePolicy policy;

  /// 只降"可再生"的轻信号：样本过密时压掉，专门治 紧张/一般 来回跳。
  static const List<RawPressure> _lightSignals = <RawPressure>[
    RawPressure.runningLow,
    RawPressure.uiHidden,
  ];

  /// 动作表按等级单调铺开（高等级 = 低等级 + 新增动作），`allows` 只做查表。
  static const List<List<TrimAction>> _actionsByLevel = <List<TrimAction>>[
    <TrimAction>[], // none
    <TrimAction>[ // gentle
      TrimAction.dropDecodeQueue,
      TrimAction.dropPrefetch,
    ],
    <TrimAction>[ // moderate
      TrimAction.dropDecodeQueue,
      TrimAction.dropPrefetch,
      TrimAction.shrinkImageCache,
      TrimAction.dropDiskIndexCache,
    ],
    <TrimAction>[ // aggressive
      TrimAction.dropDecodeQueue,
      TrimAction.dropPrefetch,
      TrimAction.shrinkImageCache,
      TrimAction.dropDiskIndexCache,
      TrimAction.dropSemanticTree,
      TrimAction.pauseVideoBuffers,
    ],
    <TrimAction>[ // emergency
      TrimAction.dropDecodeQueue,
      TrimAction.dropPrefetch,
      TrimAction.shrinkImageCache,
      TrimAction.dropDiskIndexCache,
      TrimAction.dropSemanticTree,
      TrimAction.pauseVideoBuffers,
      TrimAction.stopBackgroundWork,
    ],
  ];

  /// 原始信号 → 等级（规则 1 的信号表）。
  static TrimLevel levelOfRaw(RawPressure raw) {
    switch (raw) {
      case RawPressure.normal:
        return TrimLevel.none;
      case RawPressure.runningLow:
      case RawPressure.uiHidden:
        return TrimLevel.gentle;
      case RawPressure.runningCritical:
      case RawPressure.background:
        return TrimLevel.moderate;
      case RawPressure.complete:
        return TrimLevel.emergency;
      case RawPressure.unknown:
        return TrimLevel.none;
    }
  }

  /// 纯函数式推进：不改内部状态，返回决策 + 下一状态。
  PressureStep evaluate(PressureInput input, PressureState state) {
    final PressurePolicy p = policy;
    final int now = input.nowMs;

    // 规则 2：非法配额/负用量 → 用量档按 none，且绝不除零。
    final bool invalid = input.budgetBytes <= 0 || input.usedBytes < 0;

    double ratio = 0.0;
    TrimLevel ratioLevel = TrimLevel.none;
    if (!invalid) {
      final int clampedUsed =
          input.usedBytes > input.budgetBytes ? input.budgetBytes : input.usedBytes;
      ratio = clampedUsed / input.budgetBytes;
      if (ratio >= p.aggressiveRatio) {
        ratioLevel = TrimLevel.aggressive;
      } else if (ratio >= p.moderateRatio) {
        ratioLevel = TrimLevel.moderate;
      } else if (ratio >= p.gentleRatio) {
        ratioLevel = TrimLevel.gentle;
      }
    }

    // 规则 6：轻信号 + 窗口内样本过密 → 吃掉信号档，只用用量档。
    TrimLevel signalLevel = levelOfRaw(input.raw);
    final bool damped =
        input.samplesInWindow >= 3 && _lightSignals.contains(input.raw);
    if (damped) {
      signalLevel = TrimLevel.none;
    }

    // 规则 1：取较大者；complete 已在信号表里是 emergency，不会被用量压低。
    final TrimLevel required =
        signalLevel.index >= ratioLevel.index ? signalLevel : ratioLevel;

    // `lastLevelSinceMs` 只在状态还没建立过时间轴时作为 since 的补种。
    final int effectiveSince =
        (state.lastChangeMs == PressureState.neverMs &&
                input.lastLevelSinceMs != null)
            ? input.lastLevelSinceMs!
            : state.sinceMs;

    TrimLevel level = state.level;
    int since = state.sinceMs;
    int lastChange = state.lastChangeMs;
    int? pending = state.pendingSinceMs;
    bool changed = false;
    String reason;

    if (required == state.level) {
      // 要求等级回落到当前档：观察窗口清零，不再待升。
      pending = null;
      if (damped) {
        reason = 'dwell'; // 规则 6：抖动抑制记 dwell，不记 unknown-signal
      } else if (input.raw == RawPressure.unknown &&
          ratioLevel == TrimLevel.none) {
        reason = 'unknown-signal'; // 只在"确实没有可用信号"时才用它
      } else {
        reason = ratioLevel.index >= signalLevel.index ? 'ratio' : 'signal';
      }
    } else if (required.index > state.level.index) {
      // 规则 3 + 5：升档要过 dwell，且 dwell 晋升也受冷却约束。
      final bool isEmergency = required == TrimLevel.emergency;
      final bool cooling = !isEmergency && now - lastChange < p.cooldownMs;
      if (cooling) {
        reason = 'cooldown';
      } else if (isEmergency) {
        level = TrimLevel.emergency;
        since = now;
        lastChange = now;
        pending = null;
        changed = true;
        reason = 'signal';
      } else if (pending == null) {
        pending = now;
        reason = 'dwell';
      } else if (now - pending >= p.dwellMs) {
        level = required;
        since = pending;
        lastChange = now;
        pending = null;
        changed = true;
        reason = 'signal';
      } else {
        reason = 'dwell';
      }
    } else {
      // 规则 4：降档必须同时过 观察期 + 水位回落 + 冷却，缺一不可。
      final bool dwellOk = now - effectiveSince >= p.recoverDwellMs;
      final bool ratioOk = ratio <= p.recoverRatio;
      final bool cooldownOk = now - lastChange >= p.cooldownMs;
      if (dwellOk && ratioOk && cooldownOk) {
        level = required;
        since = now;
        lastChange = now;
        pending = null;
        changed = true;
      }
      reason = 'recover';
    }

    // 规则 9：目标水位取 budget * targetRatioAfterTrim，非 none 才给动作。
    int targetBytes = 0;
    int bytesToRelease = 0;
    if (level != TrimLevel.none && !invalid) {
      targetBytes = (input.budgetBytes * p.targetRatioAfterTrim).floor();
      if (targetBytes < 0) {
        targetBytes = 0;
      }
      // 规则 2：释放量按真实 used 算（clamp 只用于算 ratio）。
      bytesToRelease = input.usedBytes - targetBytes;
      if (bytesToRelease < 0) {
        bytesToRelease = 0;
      }
    }

    // 规则 2：非法输入固定报 'ratio'，调用方可据此区分脏数据与真信号。
    if (invalid) {
      reason = 'ratio';
    }

    return PressureStep(
      decision: PressureDecision(
        level: level,
        previousLevel: state.level,
        changed: changed,
        reason: reason,
        targetBytes: targetBytes,
        bytesToRelease: bytesToRelease,
      ),
      next: PressureState(
        level: level,
        sinceMs: since,
        lastChangeMs: lastChange,
        pendingSinceMs: pending,
      ),
    );
  }

  /// 当前等级是否允许某类动作（规则 7，严格单调）。
  bool allows(TrimLevel level, TrimAction action) =>
      _actionsByLevel[level.index].contains(action);
}

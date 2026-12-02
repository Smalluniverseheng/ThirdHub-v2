// file: lib/core/video/visibility_arbiter.dart
import 'dart:collection';

/// 一帧里某张卡的可见性快照。
/// 按 key 判等：同一张卡只保留一条最新测量值；比例/距离/时间戳会变，
/// 不能参与身份判定，否则同 key 的新报告会被当成另一张卡。
class CardVisibility {
  final String key;
  final double visibleRatio;
  final double centerDistancePx;
  final int atMs;
  final bool isPlaying;

  const CardVisibility({
    required this.key,
    required this.visibleRatio,
    required this.centerDistancePx,
    required this.atMs,
    this.isPlaying = false,
  });

  @override
  bool operator ==(Object other) => other is CardVisibility && other.key == key;

  @override
  int get hashCode => key.hashCode;
}

enum ArbiterDecision { keepCurrent, switchTo, pauseAll }

/// 播放动作的唯一出口。仲裁器不认识任何具体播放器，单测用假端口断言调用序列。
abstract class PlaybackPort {
  void play(String key);
  void pause(String key);
  void stop(String key);
}

/// 同一时刻只允许一个 owner 在播；切换需要 margin + dwell 双重确认。
class VisibilityArbiter {
  final PlaybackPort port;
  final double minVisibleRatio;
  final double switchMarginRatio;
  final int dwellMs;
  final double centerDistanceWeight;
  final int Function() nowMs;
  final void Function(int delayMs, void Function()) schedule;

  /// 宿主收到合并评估回调后可自行 evaluate()+apply()。
  /// 标准库 Timer 的时间不可注入，这里用注入的 schedule 替代，测试不真等。
  void Function()? onScheduledEvaluate;

  final Map<String, CardVisibility> _reports = <String, CardVisibility>{};
  final LinkedHashSet<String> _everPlayed = LinkedHashSet<String>();
  int? _latestAtMs;
  String? _owner;
  String? _switchTarget;
  String? _candidateKey;
  int _candidateSinceMs = 0;
  bool _probeScheduled = false;
  bool _disposed = false;

  VisibilityArbiter({
    required this.port,
    required this.nowMs,
    required this.schedule,
    this.minVisibleRatio = 0.6,
    this.switchMarginRatio = 0.15,
    this.dwellMs = 400,
    this.centerDistanceWeight = 0.5,
  });

  String? get owner => _owner;

  /// evaluate() 返回 switchTo 时，目标 key 从这里取；apply() 消费后清空。
  String? get switchTarget => _switchTarget;

  /// 收集一次可见性报告。
  /// 乱序保护：atMs 严格小于已知最新时间的报告直接丢弃；
  /// atMs 相等时后到者覆盖（同一毫秒内不存在有效先后，约定后到为准）。
  /// schedule 用来把同一帧的多次 report 合并成一次宿主驱动的评估。
  void report(CardVisibility v) {
    if (_disposed) return;
    final latest = _latestAtMs;
    if (latest != null && v.atMs < latest) return;
    _latestAtMs = v.atMs;
    _reports[v.key] = v;
    if (!_probeScheduled) {
      _probeScheduled = true;
      schedule(0, () {
        _probeScheduled = false;
        final cb = onScheduledEvaluate;
        if (cb != null) cb();
      });
    }
  }

  /// 综合得分：可见比例减去中心距离惩罚。
  /// 标准库没有视口尺寸信息，这里用 1000px 参考尺度把中心距离归一到比例量纲。
  double _score(CardVisibility v) {
    double normalized = v.centerDistancePx / 1000.0;
    if (normalized < 0) normalized = 0;
    if (normalized > 1) normalized = 1;
    return v.visibleRatio - centerDistanceWeight * normalized;
  }

  CardVisibility? _bestEligible() {
    CardVisibility? best;
    for (final CardVisibility v in _reports.values) {
      if (v.visibleRatio < minVisibleRatio || v.visibleRatio > 1) continue;
      if (best == null) {
        best = v;
        continue;
      }
      final double bestScore = _score(best);
      final double score = _score(v);
      // 分数相同按 key 定序，避免不同轮次因 map 遍历顺序出现抖动。
      if (score > bestScore ||
          (score == bestScore && v.key.compareTo(best.key) < 0)) {
        best = v;
      }
    }
    return best;
  }

  void _resetStreak() {
    _candidateKey = null;
    _candidateSinceMs = 0;
  }

  /// 决策规则：
  /// 1) 没有卡达到 minVisibleRatio -> pauseAll；
  /// 2) 当前 owner 仍达标且没有别的卡高出 switchMarginRatio -> keepCurrent；
  /// 3) 有卡超出且该优势持续 dwellMs -> switchTo；切换后 dwell 计时清零；
  /// 4) 停留期赢家变化 -> 计时从新赢家重新开始。
  /// evaluate 只读报告并更新内部计时状态，绝不碰 PlaybackPort。
  ArbiterDecision evaluate() {
    if (_disposed) return ArbiterDecision.keepCurrent;
    final int now = nowMs();
    final CardVisibility? best = _bestEligible();
    _switchTarget = null;

    if (best == null) {
      _resetStreak();
      return ArbiterDecision.pauseAll;
    }

    final String? ownerKey = _owner;
    // 首帧/owner 被摘掉：直接选人，不让首播等 dwell。
    if (ownerKey == null) {
      _resetStreak();
      _switchTarget = best.key;
      return ArbiterDecision.switchTo;
    }

    final CardVisibility? ownerReport = _reports[ownerKey];
    final bool ownerEligible = ownerReport != null &&
        ownerReport.visibleRatio >= minVisibleRatio &&
        ownerReport.visibleRatio <= 1;

    if (ownerEligible) {
      // ownerReport 已在上面做过 null 判定并提升为非空，这里不再加 `!`（analyzer: unnecessary_non_null_assertion）。
      final double advantage = _score(best) - _score(ownerReport);
      if (best.key == ownerKey || advantage <= switchMarginRatio) {
        _resetStreak();
        return ArbiterDecision.keepCurrent;
      }
    }

    if (_candidateKey != best.key) {
      _candidateKey = best.key;
      _candidateSinceMs = now;
    }
    if (now - _candidateSinceMs >= dwellMs) {
      _switchTarget = best.key;
      return ArbiterDecision.switchTo;
    }
    return ArbiterDecision.keepCurrent;
  }

  /// 真正执行决策。切换时先 pause 旧 owner 再 play 新 owner：
  /// 顺序不能反，否则两个解码器同时存活会抢同一个硬解实例（花屏/崩溃）。
  void apply(ArbiterDecision d) {
    if (_disposed) return;
    if (d == ArbiterDecision.keepCurrent) return;

    if (d == ArbiterDecision.pauseAll) {
      final String? old = _owner;
      if (old != null) {
        port.pause(old);
        _owner = null;
      }
      _switchTarget = null;
      _resetStreak();
      return;
    }

    final String? next = _switchTarget;
    if (next == null) return;
    if (_owner == next) {
      // 同一 key 不重复 play；连续两次 apply(switchTo) 只起播一次。
      _switchTarget = null;
      _resetStreak();
      return;
    }
    final String? old = _owner;
    if (old != null) port.pause(old);
    port.play(next);
    _everPlayed.add(next);
    _owner = next;
    _switchTarget = null;
    _resetStreak();
  }

  /// 卡被回收时必须摘掉，否则它会一直是 owner。
  /// 回收的卡已从 _everPlayed 移除，dispose 不再对它发 stop。
  void removeCard(String key) {
    if (_disposed) return;
    _reports.remove(key);
    _everPlayed.remove(key);
    if (_candidateKey == key) _resetStreak();
    if (_owner == key) {
      port.stop(key);
      _owner = null;
      _switchTarget = null;
    }
  }

  /// stop 所有曾 play 过且尚未回收的 key，之后 report/apply 静默忽略。
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    for (final String key in _everPlayed) {
      port.stop(key);
    }
    _reports.clear();
    _owner = null;
    _switchTarget = null;
    _resetStreak();
  }
}

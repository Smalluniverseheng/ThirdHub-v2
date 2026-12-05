// file: lib/core/metrics/viewability.dart

/// 列表曝光统计与停留时长去抖（纯逻辑，不依赖 Flutter / dart:io / 系统时钟）。
///
/// 语义总览：
/// - 身份只认业务 key，`items` 顺序不参与计算；
/// - 停留时长从"可见比例首次达到阈值那一帧"起算；
/// - `dt` 只在连续达标帧之间累加，时钟回拨按 0 处理且不重置锚点，
///   超过 `maxFrameMs` 的间隔被截断（防后台挂起回来一次性加几百秒）；
/// - 断帧重算：连续段中断后再次达标，累计时长从 0 重算；
///   `gapToleranceMs > 0` 时允许短暂中断视为"没断"；
/// - 达标 ≠ 曝光：连续段累计 >= `minDwellSeconds` 且本会话未产出过才上报；
/// - 去重按 (sessionId, key)，`newSession` 清空会话状态，
///   但 `impressionCount` 与未取走的待上报批次不受影响（保证恒等式）。
library;

/// 一帧里某个条目的位置信息。
class ItemRect {
  const ItemRect({
    required this.key,
    required this.top,
    required this.height,
  });

  final String key;

  /// 内容坐标顶边（会被视口裁）。
  final double top;

  /// 条目高度；<= 0 或非有限值视为"未知"。
  final double height;
}

/// 一条达标记录（同一 key 在同一会话内只产出一次）。
class Impression {
  const Impression({
    required this.key,
    required this.firstVisibleAtMs,
    required this.qualifyingSeconds,
  });

  final String key;

  /// 首次达标那一帧（本段起算帧）的时间戳。
  final int firstVisibleAtMs;

  /// 最终计入的停留秒数（去抖后的连续段累计）。
  final double qualifyingSeconds;
}

/// 每帧的裁决结果。
class FrameVerdict {
  const FrameVerdict({
    required this.qualifiedKeys,
    required this.entered,
    required this.left,
    required this.resetKeys,
  });

  /// 本帧达到可见比例阈值的 key（**不代表已计曝光**）。
  final List<String> qualifiedKeys;

  /// 本帧首次达标（由不达标变为达标）的 key。
  final List<String> entered;

  /// 本帧从达标变为不达标的 key。
  final List<String> left;

  /// 因断帧被清零重算的 key（累计时长归零）。
  final List<String> resetKeys;
}

/// 单个 key 的会话内跟踪状态。
class _KeyState {
  /// 当前是否处于一个连续达标段内（含宽限期内的短暂中断）。
  bool inSegment = false;

  /// 上一帧是否达标（用于 entered / left 的事实性判定）。
  bool qualifiedLastFrame = false;

  /// 本段是否已跨过 `minDwellSeconds` 门槛（产出过曝光或已计 dedupe）。
  bool thresholdCrossed = false;

  /// 本段累计停留秒数（去抖后）。
  double dwell = 0.0;

  /// 本段起算帧的时间戳。
  int segmentStartMs = 0;

  /// 最近一次达标帧的时间戳（dt 锚点）。
  int lastQualifiedMs = 0;
}

class ViewabilityTracker {
  ViewabilityTracker({
    required int viewportTop,
    required int viewportHeight,
    double visibleRatio = 0.5,
    double minDwellSeconds = 1.0,
    int gapToleranceMs = 0,
    int sessionId = 0,
    int maxFrameMs = 500,
  })  : _viewportTop = viewportTop,
        _viewportHeight = viewportHeight,
        _visibleRatio = _clampRatio(visibleRatio),
        _minDwellSeconds =
            (minDwellSeconds.isNaN || minDwellSeconds <= 0)
                ? 0.0
                : minDwellSeconds,
        _gapToleranceMs = gapToleranceMs <= 0 ? 0 : gapToleranceMs,
        _sessionId = sessionId,
        _maxFrameMs = maxFrameMs <= 0 ? 0 : maxFrameMs;

  /// 可见比例阈值：`<= 0` 按 0 处理（`ratio == 0` 也达标，这是规格），
  /// `> 1` 夹到 1，NaN 按 0 处理（脏入参永不抛）。
  static double _clampRatio(double r) {
    if (r.isNaN || r <= 0) return 0.0;
    if (r > 1) return 1.0;
    return r;
  }

  int _viewportTop;
  int _viewportHeight;
  double _visibleRatio;
  final double _minDwellSeconds;
  final int _gapToleranceMs;
  final int _maxFrameMs;
  int _sessionId;

  final Map<String, _KeyState> _states = <String, _KeyState>{};
  final Set<String> _impressed = <String>{};
  List<Impression> _pending = <Impression>[];

  int _impressionCount = 0;
  int _droppedShortCount = 0;
  int _dedupedCount = 0;
  int _badItemCount = 0;

  /// 视口变了要更新（否则比例全错）。
  ///
  /// 只影响下一帧，本身不产生 entered / left / resetKeys，也不重算历史。
  void setViewport({required int viewportTop, required int viewportHeight}) {
    _viewportTop = viewportTop;
    _viewportHeight = viewportHeight;
  }

  /// 当前会话 id（去重维度之一，随 [newSession] 更换）。
  int get sessionId => _sessionId;

  /// 喂一帧。`nowMs` 必传且单调（回拨由实现兜底：dt 按 0 且不动锚点）。
  FrameVerdict onFrame({
    required List<ItemRect> items,
    required int nowMs,
  }) {
    // ---- 入参清洗：空 key、非法高度、一帧内重复 key 一律计 badItem 并跳过 ----
    final Set<String> seen = <String>{};
    final List<ItemRect> valid = <ItemRect>[];
    for (final ItemRect it in items) {
      if (it.key.isEmpty) {
        _badItemCount++;
        continue;
      }
      if (it.height <= 0 || !it.height.isFinite) {
        _badItemCount++;
        continue;
      }
      if (!it.top.isFinite) {
        // 非有限 top 无法计算交集，按脏数据跳过（永不抛）。
        _badItemCount++;
        continue;
      }
      if (!seen.add(it.key)) {
        // 同一 key 一帧出现多次：只认第一条，其余计脏。
        _badItemCount++;
        continue;
      }
      valid.add(it);
    }

    const FrameVerdict emptyVerdict = FrameVerdict(
      qualifiedKeys: <String>[],
      entered: <String>[],
      left: <String>[],
      resetKeys: <String>[],
    );

    // 空列表：不换算任何状态（换 tab / 列表暂空 ≠ 用户看完了）。
    if (valid.isEmpty) {
      return emptyVerdict;
    }

    // 视口无效（高度 <= 0、NaN 不可能经 int 传入但负 top 视为不可见帧）：
    // 本帧所有条目不达标，且不清任何状态、不产生 left / reset。
    if (_viewportHeight <= 0 || _viewportTop < 0) {
      return emptyVerdict;
    }

    // ---- 计算本帧达标集合（顺序即 items 中首次出现顺序，仅用于返回） ----
    final double vpTop = _viewportTop.toDouble();
    final double vpBottom = vpTop + _viewportHeight;
    final List<String> qualifiedKeys = <String>[];
    final Set<String> qualified = <String>{};
    for (final ItemRect it in valid) {
      final double interTop = it.top > vpTop ? it.top : vpTop;
      final double interBottom =
          (it.top + it.height) < vpBottom ? (it.top + it.height) : vpBottom;
      double inter = interBottom - interTop;
      if (inter.isNaN || inter < 0) inter = 0;
      final double ratio = inter / it.height;
      // 闭区间：ratio >= visibleRatio 即达标。
      if (ratio >= _visibleRatio) {
        qualified.add(it.key);
        qualifiedKeys.add(it.key);
      }
    }

    final List<String> entered = <String>[];
    final List<String> left = <String>[];
    final List<String> resetKeys = <String>[];

    for (final ItemRect it in valid) {
      final String key = it.key;
      if (qualified.contains(key)) {
        _onQualified(key, nowMs, entered, resetKeys);
      } else {
        _onNotQualified(key, nowMs, left);
      }
      // 注意：本帧缺席的 key 不做任何处理（缺席 ≠ 离开，状态保留）。
    }

    return FrameVerdict(
      qualifiedKeys: qualifiedKeys,
      entered: entered,
      left: left,
      resetKeys: resetKeys,
    );
  }

  void _onQualified(
    String key,
    int nowMs,
    List<String> entered,
    List<String> resetKeys,
  ) {
    _KeyState? st = _states[key];
    if (st == null) {
      // 首次达标：从这一帧起算（而不是从首次出现在 items 起算）。
      st = _KeyState()
        ..inSegment = true
        ..qualifiedLastFrame = true
        ..segmentStartMs = nowMs
        ..lastQualifiedMs = nowMs;
      _states[key] = st;
      entered.add(key);
    } else if (st.qualifiedLastFrame) {
      // 连续达标：累加 dt（回拨按 0 且不动锚点，超长间隔按 maxFrameMs 截断）。
      int dt = nowMs - st.lastQualifiedMs;
      if (dt < 0) {
        dt = 0; // 时钟回拨：不累加、不重置锚点。
      } else {
        st.lastQualifiedMs = nowMs;
      }
      if (dt > _maxFrameMs) dt = _maxFrameMs;
      st.dwell += dt / 1000.0;
    } else if (st.inSegment) {
      // 宽限期内的短暂中断后恢复：段没断，但中断期间不计时长（规则 4）。
      st.qualifiedLastFrame = true;
      st.lastQualifiedMs = nowMs;
      entered.add(key);
    } else {
      // 段已断，再次达标：累计从这一刻重新算 0。
      resetKeys.add(key);
      entered.add(key);
      st
        ..inSegment = true
        ..qualifiedLastFrame = true
        ..thresholdCrossed = false
        ..dwell = 0.0
        ..segmentStartMs = nowMs
        ..lastQualifiedMs = nowMs;
    }

    // 达标 ≠ 曝光：跨过门槛且本会话未产出过，才在这一帧产出。
    if (!st.thresholdCrossed && st.dwell >= _minDwellSeconds) {
      st.thresholdCrossed = true;
      if (_impressed.contains(key)) {
        _dedupedCount++;
      } else {
        _impressed.add(key);
        _impressionCount++;
        _pending.add(
          Impression(
            key: key,
            firstVisibleAtMs: st.segmentStartMs,
            qualifyingSeconds: st.dwell,
          ),
        );
      }
    }
  }

  void _onNotQualified(String key, int nowMs, List<String> left) {
    final _KeyState? st = _states[key];
    if (st == null) return;
    if (st.qualifiedLastFrame) {
      // 事实性转变：上一帧达标、本帧不达标 → left。
      left.add(key);
      st.qualifiedLastFrame = false;
      if (_withinGap(nowMs, st)) return; // 宽限期内视为没断。
      _breakSegment(st);
    } else if (st.inSegment) {
      // 已处于宽限中断中：间隔超出宽限才真正断段。
      if (_withinGap(nowMs, st)) return;
      _breakSegment(st);
    }
  }

  bool _withinGap(int nowMs, _KeyState st) {
    if (_gapToleranceMs <= 0) return false;
    final int gap = nowMs - st.lastQualifiedMs;
    return gap >= 0 && gap <= _gapToleranceMs;
  }

  void _breakSegment(_KeyState st) {
    st.inSegment = false;
    // 不足门槛的段被清零：每清一段计 1 次（不是每个 key 计 1 次）。
    if (!st.thresholdCrossed) _droppedShortCount++;
    st.dwell = 0.0;
  }

  /// 某 key 当前累计的连续停留秒数（已去抖）。
  double dwellOf(String key) => _states[key]?.dwell ?? 0.0;

  /// 该 key 是否已经产出过曝光（本会话内）。
  bool hasImpression(String key) => _impressed.contains(key);

  /// 取出并清空待上报批次（只含已产出曝光的记录）。
  ///
  /// 返回的是快照：之后的任何操作都不会修改这份列表。
  List<Impression> drainImpressions() {
    final List<Impression> out = List<Impression>.unmodifiable(_pending);
    _pending = <Impression>[];
    return out;
  }

  /// 开始新的访问会话：清空每 key 状态与"已产出"表。
  ///
  /// 注意：`impressionCount` 累计不清零；未取走的待上报批次保留，
  /// 以保证 `impressionCount == Σ drainImpressions().length` 恒等。
  void newSession(int sessionId) {
    _sessionId = sessionId;
    _states.clear();
    _impressed.clear();
  }

  /// 产出的曝光总数（累计，不清零）。
  int get impressionCount => _impressionCount;

  /// 因"达标但总时长达不到门槛"而没有产出的次数。
  int get droppedShortCount => _droppedShortCount;

  /// 因重复（同会话同 key）而没有产出的次数。
  int get dedupedCount => _dedupedCount;

  /// 因脏入参被忽略的条目数。
  int get badItemCount => _badItemCount;
}

// file: lib/core/feed/sticky_bottom.dart

import 'dart:math' as math;

/// 滚动快照（每帧由调用方喂进来，本类不持有 ScrollController）。
class FeedScrollSnapshot {
  const FeedScrollSnapshot({
    required this.offset,
    required this.maxExtent,
    required this.viewportExtent,
    required this.isDragging,
  });

  /// 当前滚动偏移。
  final double offset;

  /// 内容总高 - 视口高（可能还在增长，也可能是估算值）。
  final double maxExtent;

  /// 视口高度。
  final double viewportExtent;

  /// 用户手指/鼠标正在拖（手势中）。
  final bool isDragging;

  @override
  String toString() => 'FeedScrollSnapshot(offset: $offset, '
      'maxExtent: $maxExtent, viewportExtent: $viewportExtent, '
      'isDragging: $isDragging)';
}

/// 一次列表变更。
class FeedMutation {
  const FeedMutation({
    required this.insertedCount,
    required this.removedCount,
    required this.insertedHeightAboveViewport,
    required this.isSelf,
  });

  /// 新增条数（删为 0）。
  final int insertedCount;

  /// 删除条数（增为 0）。
  final int removedCount;

  /// 插到视口上方的总高度（估算也要给值）。
  final double insertedHeightAboveViewport;

  /// 是否本人操作触发（发消息、点“回到底部”等）。
  final bool isSelf;

  @override
  String toString() => 'FeedMutation(insertedCount: $insertedCount, '
      'removedCount: $removedCount, '
      'insertedHeightAboveViewport: $insertedHeightAboveViewport, '
      'isSelf: $isSelf)';
}

enum FollowDecision { keep, follow, compensate }

/// 一次求解的完整输出。
class FeedFollowPlan {
  const FeedFollowPlan({
    required this.decision,
    required this.offsetDelta,
    required this.unreadCount,
    required this.stuck,
    required this.reason,
  });

  final FollowDecision decision;

  /// 需要追加到滚动偏移的增量（可为负）。
  final double offsetDelta;

  /// 对外展示的未读数（已按 unreadCap 封顶）。
  final int unreadCount;

  /// 是否处于“脱离态”（用户主动离开底部）。
  final bool stuck;

  /// 'ok' | 'self' | 'stuck' | 'near-bottom' | 'bad-input' | 'estimated'
  final String reason;

  @override
  String toString() => 'FeedFollowPlan(decision: ${decision.name}, '
      'offsetDelta: $offsetDelta, unreadCount: $unreadCount, '
      'stuck: $stuck, reason: $reason)';
}

/// 贴底跟随求解器：只做纯逻辑，不碰任何 Flutter 类型。
///
/// 构造**故意不是 `const`**：本类持有可变意图状态（unread / stuck），
/// 而 Dart 的 const 实例是规范化（canonicalized）的同一对象 —— 两个
/// `const StickyBottomSolver()` 会共享同一份状态，表现为「两个列表共用未读数、
/// 一个滚走另一个也变成脱离态」。要独立状态就只能是每个列表 new 一个实例。
class StickyBottomSolver {
  StickyBottomSolver({
    double nearBottomPx = defaultNearBottomPx,
    int unreadCap = defaultUnreadCap,
  })  : _nearBottomPx = nearBottomPx,
        _unreadCap = unreadCap;

  /// 贴底阈值默认值。
  static const double defaultNearBottomPx = 48;

  /// 未读展示上限默认值。
  static const int defaultUnreadCap = 99;

  final double _nearBottomPx;
  final int _unreadCap;

  int _unread = 0;
  bool _stuck = false;

  /// 距底多少像素视为贴底（恒 > 0，非有限值回落 48）。
  double get nearBottomPx {
    final double raw = _nearBottomPx;
    if (!raw.isFinite || raw <= 0) {
      return defaultNearBottomPx;
    }
    return raw;
  }

  /// 对外展示上限（<= 0 表示对外恒 0，但内部仍记真实值）。
  int get unreadCap {
    final int raw = _unreadCap;
    return raw <= 0 ? 0 : raw;
  }

  /// 只读当前未读（不清零、不封顶）。
  int get unread => _unread;

  /// 只读当前是否处于脱离态。
  bool get stuck => _stuck;

  /// 用户手势结束或滚动位置变化时调用：更新“贴底/脱离”意图。
  ///
  /// [scrolledByUser] 为 true 表示这次位置变化来自用户手势；
  /// 自动跟随导致的变化必须传 false —— 它绝不能把用户从脱离态“救”回来。
  void onScrolled(FeedScrollSnapshot snapshot, {required bool scrolledByUser}) {
    if (!scrolledByUser) {
      return;
    }
    _stuck = !_isNearBottom(
      _num(snapshot.offset),
      _nonNegative(_num(snapshot.maxExtent)),
    );
  }

  /// 列表发生变更后调用，得到本帧决策。
  FeedFollowPlan onMutation(
    FeedScrollSnapshot snapshot,
    FeedMutation mutation,
  ) {
    final double offset = _num(snapshot.offset);
    final double maxExtent = _nonNegative(_num(snapshot.maxExtent));
    final double insertHeight = _num(mutation.insertedHeightAboveViewport);

    int insertedCount = _count(mutation.insertedCount);
    int removedCount = _count(mutation.removedCount);

    String reason = 'ok';
    if (insertedCount > 0 && removedCount > 0) {
      // 互斥字段同时给值：以新增为准，并在 reason 上暴露异常。
      removedCount = 0;
      reason = 'bad-input';
    }


    // 规则 4：本人操作恒跟到底，忽略脱离态。
    if (mutation.isSelf) {
      _unread = 0;
      _stuck = false;
      return FeedFollowPlan(
        decision: FollowDecision.follow,
        offsetDelta: 0,
        unreadCount: _exposedUnread(),
        stuck: false,
        reason: 'self',
      );
    }

    // 规则 5/6：脱离态。
    if (_stuck) {
      if (insertedCount > 0) {
        _unread = _unread + insertedCount;
        return FeedFollowPlan(
          decision: FollowDecision.keep,
          offsetDelta: insertHeight,
          unreadCount: _exposedUnread(),
          stuck: true,
          reason: reason == 'bad-input' ? 'bad-input' : 'stuck',
        );
      }
      // 纯删除（或空变更）：只把越界 offset 夹回，不去动一个正在上看的用户。
      return FeedFollowPlan(
        decision: FollowDecision.keep,
        offsetDelta: offset > maxExtent ? maxExtent - offset : 0.0,
        unreadCount: _exposedUnread(),
        stuck: true,
        reason: reason == 'bad-input' ? 'bad-input' : 'stuck',
      );
    }

    // 规则 7：贴底态新增 —— 跟着走，未读清零。
    if (insertedCount > 0) {
      _unread = 0;
      return FeedFollowPlan(
        decision: FollowDecision.follow,
        offsetDelta: 0,
        unreadCount: _exposedUnread(),
        stuck: false,
        reason: reason == 'bad-input' ? 'bad-input' : 'near-bottom',
      );
    }

    // 贴底态无新增（纯删除或空变更）：保持跟底，删除高度由框架回收。
    return FeedFollowPlan(
      decision: FollowDecision.follow,
      offsetDelta: 0,
      unreadCount: _exposedUnread(),
      stuck: false,
      reason: reason == 'bad-input' ? 'bad-input' : 'ok',
    );
  }

  /// 条目高度从估算变成实测（总高变化）后调用：只需要“若贴底则重新追底”。
  FeedFollowPlan onExtentChanged(FeedScrollSnapshot snapshot) {
    if (_stuck) {
      return FeedFollowPlan(
        decision: FollowDecision.keep,
        offsetDelta: 0,
        unreadCount: _exposedUnread(),
        stuck: true,
        reason: 'stuck',
      );
    }
    return FeedFollowPlan(
      decision: FollowDecision.follow,
      offsetDelta: 0,
      unreadCount: _exposedUnread(),
      stuck: false,
      reason: 'estimated',
    );
  }

  /// 用户点“回到底部”。
  FeedFollowPlan jumpToBottom(FeedScrollSnapshot snapshot) {
    final double offset = _num(snapshot.offset);
    final double maxExtent = _nonNegative(_num(snapshot.maxExtent));
    _unread = 0;
    _stuck = false;
    return FeedFollowPlan(
      decision: FollowDecision.follow,
      offsetDelta: maxExtent - offset,
      unreadCount: _exposedUnread(),
      stuck: false,
      reason: 'ok',
    );
  }

  /// 规则 10：对外展示值 = min(unread, unreadCap)，cap <= 0 时恒 0。
  int _exposedUnread() {
    final int cap = unreadCap;
    if (cap <= 0) {
      return 0;
    }
    return math.min(_unread, cap);
  }

  /// 规则 1：只看距离，不看 offset == maxExtent；过滚按 0。
  bool _isNearBottom(double offset, double maxExtent) {
    final double raw = maxExtent - offset;
    final double remaining = raw < 0 ? 0.0 : raw;
    return remaining <= nearBottomPx;
  }

  /// 规则 11：NaN / Infinity 一律按 0 代入。
  static double _num(double value) => value.isFinite ? value : 0.0;

  static double _nonNegative(double value) => value < 0 ? 0.0 : value;

  static int _count(int value) => value < 0 ? 0 : value;
}

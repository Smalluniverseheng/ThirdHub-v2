// file: lib/core/sched/yield_policy.dart
//
// TH-045 统一让出策略。
// 媒体扫描器与帧预算调度器共用这一套判定 / 统计，签名统一为 [YieldFn]。
//
// 依赖约束：只 import dart:async（dart:core 隐式可用），不 import package:flutter，
// 不引三方包。时钟与「帧结束」全部注入，因此本文件可脱离 Flutter 在纯 Dart 下单测。
//
// 关键语义（全部闭区间，边界见注释）：
//   1) elapsedUs = clamp0(now() - frameStart)；elapsedUs >= budgetUs 才真让出一帧。
//   2) 真让出 = await「本帧结束」，结束后才把基准重设为 now()。
//   3) 连续 maxLoopBacks 次未让出 → 下一次强制让出（防饿死）。

import 'dart:async';

/// 统一让出函数签名。扫描器的 `Future<void> yieldNow()` 与调度器的
/// `Future<void> yieldToFrame()` 都能收敛到这个 typedef（见 [YieldPolicy.yieldFn]）。
typedef YieldFn = Future<void> Function();

/// 注意：方法**不能**命名为 `yield`——Dart 里 `yield` 在 async 体内是关键字，
/// `await policy.yield()` 会直接编译失败（实测 async_keyword_used_as_identifier）。
///
/// 让出策略。可变状态只有「本帧起点」与「连续未让出次数」，非线程安全，
/// 但 Dart 单 isolate 内每个调度器持有一个实例即可。
class YieldPolicy {
  /// [now] 返回**微秒**时间戳（注入，禁止内部用 DateTime.now / Stopwatch）。
  /// [endOfFrame] 注入「等到本帧结束」的能力；为 null 时降级为
  /// `Future<void>.delayed(Duration.zero)`，**这只能把控制权还给 event loop 尾部，
  /// 并不等于让出一帧**（真机上仍在同一帧内被插回，正是本次要修掉的问题）。
  /// [budgetUs] 本帧可用预算，默认 8000us = 8ms。
  /// [maxLoopBacks] 连续只回 event loop 的次数上限，达到即强制让出。
  YieldPolicy({
    required int Function() now,
    Future<void> Function()? endOfFrame,
    this.budgetUs = 8000,
    this.maxLoopBacks = 64,
  })  : _now = now,
        _endOfFrame = endOfFrame,
        // 构造即视为「当前帧已开始」，避免首帧没有基准。
        _frameStartUs = now();

  final int Function() _now;
  final Future<void> Function()? _endOfFrame;

  /// 本帧预算（微秒）。`budgetUs <= 0` 时 `elapsedUs >= budgetUs` 对任意
  /// 非负 elapsedUs 恒成立，等价于「每次 yieldNow() 都真让出」。
  final int budgetUs;

  /// 防饿死阈值：连续这么多次未让出后，下一次无条件让出。
  final int maxLoopBacks;

  int _frameStartUs;

  /// 从上次真让出（或 startFrame/reset）以来，连续「只回 event loop」的次数。
  int _loopBacksInRow = 0;

  int _yields = 0;
  int _loopBacks = 0;
  int _total = 0;

  /// 核心：问一次「本帧还有预算吗」。
  ///
  /// 判定顺序固定：先算 elapsed（回拨钳 0），再看预算，再看防饿死。
  /// 不让出时返回**已完成的 Future**（不 await 任何东西，不产生新的挂起点）；
  /// 让出时返回「等到本帧结束并重设基准」的 Future。
  Future<void> yieldNow() {
    final int rawUs = _now() - _frameStartUs;
    // 时钟回拨防御：raw < 0 说明注入的时钟不单调（NTP 校时 / 测试假时钟回退）。
    // 若放任负数，elapsedUs >= budgetUs 几乎永不成立 → 扫描器永不真让出 → 饿死整帧；
    // 因此钳到 0，按「本帧刚开始」处理，走「不让出」分支，且绝不抛异常。
    final int elapsedUs = rawUs < 0 ? 0 : rawUs;

    // 闭区间：恰好等于预算就让（8000 >= 8000 == true）。
    final bool overBudget = elapsedUs >= budgetUs;
    // 防饿死，阈值取 maxLoopBacks：连续 maxLoopBacks 次未让出，第 maxLoopBacks+1 次必让。
    final bool forceYield = _loopBacksInRow >= maxLoopBacks;

    if (!overBudget && !forceYield) {
      _loopBacks++;
      _loopBacksInRow++;
      _total++;
      // 已完成 Future：调用方 await 它只多一个 microtask，不会等到下一帧。
      return Future<void>.value();
    }
    return _yieldToFrameEnd();
  }

  Future<void> _yieldToFrameEnd() async {
    final Future<void> Function()? hook = _endOfFrame;
    if (hook != null) {
      await hook();
    } else {
      // 降级路径：只能回到 event loop 尾部，**不等于让出一帧**。
      // 生产环境应注入真实帧回调（例如把 SchedulerBinding.endOfFrame 适配成 YieldFn）。
      await Future<void>.delayed(Duration.zero);
    }
    // 基准重设在「本帧结束之后」，而不是让出之前：新基准要覆盖下一帧的起点。
    _frameStartUs = _now();
    _loopBacksInRow = 0;
    _yields++;
    // 记账放在结果落定时（真让出在帧结束后、只回 loop 在同步路径），
    // 因此 await 挂起期间 total 不含这通在途调用，`total == yields + loopBacks` 恒成立。
    _total++;
  }

  /// 开新帧：重设基准并清空连续未让出计数（统计不清）。
  void startFrame() {
    _frameStartUs = _now();
    _loopBacksInRow = 0;
  }

  /// 本帧预算是否已耗尽。与 [yieldNow] 用同一条闭区间：`elapsedUs >= budgetUs`。
  bool get frameExpired {
    final int rawUs = _now() - _frameStartUs;
    final int elapsedUs = rawUs < 0 ? 0 : rawUs;
    return elapsedUs >= budgetUs;
  }

  /// 统计快照。恒等式：`stats.total == stats.yields + stats.loopBacks`。
  YieldStats get stats => YieldStats(_yields, _loopBacks, _total);

  /// 供外部按 [YieldFn] 取用（证明两处不同签名可统一到同一 typedef）。
  YieldFn get yieldFn => this.yieldNow;

  /// 每轮任务开始前调用：统计清零 + 基准重设 + 连续计数清零。
  void reset() {
    _frameStartUs = _now();
    _loopBacksInRow = 0;
    _yields = 0;
    _loopBacks = 0;
    _total = 0;
  }

  @override
  String toString() => 'YieldPolicy(budgetUs: $budgetUs, maxLoopBacks: $maxLoopBacks, '
      'stats: $stats, frameExpired: $frameExpired)';
}

/// 不可变统计快照。
class YieldStats {
  /// 真正让出帧的次数。
  final int yields;

  /// 只回 event loop 的次数。
  final int loopBacks;

  /// [YieldPolicy.yieldNow] 调用总次数，恒等于 `yields + loopBacks`。
  final int total;

  const YieldStats(this.yields, this.loopBacks, this.total);

  @override
  String toString() => 'YieldStats(yields: $yields, loopBacks: $loopBacks, total: $total)';
}

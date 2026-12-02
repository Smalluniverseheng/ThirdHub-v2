// file: lib/core/sched/yield_policy_batch.dart
//
// 把 YieldPolicy 套到「逐项批处理」上的薄执行器。
// 目的只有一个：证明扫描器 / 调度器两种不同签名的让出，都能被同一份策略驱动。

import 'dart:async';

import 'yield_policy.dart';

/// 批处理结果。异常不持续传播，只计数 + 记消息，保证后续项继续跑。
class BatchReport {
  /// 成功执行完的条数（step 正常返回或返回的 Future 正常完成）。
  final int done;

  /// step 抛异常 / Future 失败的条数。
  final int failed;

  /// 每条失败的短消息，顺序与执行顺序一致，长度恒等于 [failed]。
  final List<String> errors;

  const BatchReport({
    required this.done,
    required this.failed,
    required this.errors,
  });

  @override
  String toString() => 'BatchReport(done: $done, failed: $failed, errors: $errors)';
}

/// 逐项执行 + 每项问一次让出策略。
class BatchRunner {
  /// [budgetUs] 仅作为「与 policy 一致的预算记录」用于日志 / 断言，
  /// 判定权始终在 [YieldPolicy] 内部，这里不重复计算。
  BatchRunner({required YieldPolicy policy, this.budgetUs = 8000}) : _policy = policy;

  final YieldPolicy _policy;
  final int budgetUs;

  YieldPolicy get policy => _policy;

  /// 逐项执行 [items]，返回 [BatchReport]。
  ///
  /// 约定：
  ///  - **每项执行完都问一次** `policy.yieldNow()`（不是每 N 项批量问），
  ///    让策略自己按时间预算决定要不要真让出一帧；
  ///  - [step] 抛异常不中断循环，只计入 failed；
  ///  - 不在此处调用 `policy.startFrame()` / `policy.reset()`：基准归调用方每轮管理，
  ///    这样同一 policy 可以被扫描器与调度器共用而不互相踩基准。
  Future<BatchReport> run<T>(
    Iterable<T> items,
    FutureOr<void> Function(T item) step,
  ) async {
    int done = 0;
    int failed = 0;
    int index = 0;
    final List<String> errors = <String>[];

    for (final T item in items) {
      final int i = index++;
      try {
        await step(item);
        done++;
      } catch (error) {
        failed++;
        // 只记录，不 rethrow：单项失败不该中断整批扫描。
        errors.add('index $i: $error');
      }
      // 每项都问，让策略决定（本帧还有预算 → 零成本继续；超了 → 真等到帧结束）。
      await _policy.yieldNow();
    }

    return BatchReport(done: done, failed: failed, errors: errors);
  }
}

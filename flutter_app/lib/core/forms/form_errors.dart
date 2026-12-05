// file: lib/core/forms/form_errors.dart
//
// 表单校验错误聚合与首个错误定位（纯逻辑，不依赖 Flutter）。

import 'dart:math' as math;

/// 错误严重度，数值越大越重。
enum ErrorSeverity {
  info(0),
  warning(1),
  error(2),
  blocking(3);

  const ErrorSeverity(this.value);

  /// 可比较的权重，越大越严重。
  final int value;
}

/// 一条校验失败。code 是稳定的机器码（如 'required'），message 只是兜底文案。
class FieldError {
  const FieldError({
    required this.fieldKey,
    required this.code,
    required this.severity,
    this.message,
    this.args = const <String, String>{},
  });
  final String fieldKey;
  final String code;
  final ErrorSeverity severity;
  final String? message;
  final Map<String, String> args;
}

/// 字段的布局与可见性事实（由 UI 层采集后传进来）。
class FieldMeta {
  const FieldMeta({
    required this.key,
    required this.top, // 在内容坐标系里的顶边
    required this.height,
    this.visible = true, // 当前是否已渲染
    this.insideCollapsed = false, // 是否在已折叠的面板里
    this.enabled = true,
  });
  final String key;
  final double top;
  final double height;
  final bool visible;
  final bool insideCollapsed;
  final bool enabled;

  double get bottom => top + height;
  bool get canFocus => visible && !insideCollapsed && enabled;
}

/// 某个字段最终要显示的那一条错误。
class FieldIssue {
  const FieldIssue({
    required this.fieldKey,
    required this.code,
    required this.severity,
    required this.droppedCount, // 被合并掉的同字段错误条数
    this.message,
    this.args = const <String, String>{},
  });
  final String fieldKey;
  final String code;
  final ErrorSeverity severity;
  final int droppedCount;
  final String? message;
  final Map<String, String> args;
}

/// 滚动目标：滚到第一个可见错误字段。
class ScrollTarget {
  const ScrollTarget({
    required this.fieldKey,
    required this.rawOffset, // 把该字段顶边对齐到视口顶部所需偏移（未夹取）
    required this.offset, // 夹取后真正要设的偏移
    required this.clamped,
    required this.reason, // 'ok' | 'no-target' | 'already-visible' | 'bad-input'
  });
  final String fieldKey;
  final double rawOffset;
  final double offset;
  final bool clamped;
  final String reason;
}

class FormErrorPlan {
  const FormErrorPlan({
    required this.issues, // 按布局顺序，只含可见字段
    required this.hiddenKeys, // 有错但不可聚焦的字段，按布局顺序
    required this.firstErrorKey, // 首个可见错误字段；没有则 null
    required this.scroll, // 滚动目标
    required this.hasBlocking,
    required this.totalErrors, // 合并后的问题条数
    required this.rawErrorCount, // 合并前的原始条数（不含空 fieldKey 被丢弃的）
  });
  final List<FieldIssue> issues;
  final List<String> hiddenKeys;
  final String? firstErrorKey;
  final ScrollTarget scroll;
  final bool hasBlocking;
  final int totalErrors;
  final int rawErrorCount;
}

/// 内部：字段元数据 + 净化后的排序/聚焦事实。
class _MetaEntry {
  const _MetaEntry({
    required this.meta,
    required this.index,
    required this.sortTop,
    required this.focusable,
  });
  final FieldMeta meta;

  /// 在传入列表中的下标，用作 top 平票时的稳定二级排序键。
  final int index;

  /// 参与排序的 top；脏数据（非有限 / 高为负）按 0 处理。
  final double sortTop;

  /// 净化后的可聚焦性：布局数据合法且 meta.canFocus。
  final bool focusable;
}

class FormErrorRouter {
  const FormErrorRouter({
    this.viewportTop = 0.0,
    this.viewportHeight = 800.0,
    this.contentExtent = 0.0, // 内容总高；<=0 视为未知
    this.stickyHeaderHeight = 0.0, // 吸顶栏高度，滚动要给它让位
    this.topPadding = 12.0, // 滚到字段时的额外留白
    this.alreadyVisibleRatio = 0.6, // 已可见到这个比例就不滚
    this.mergeSameField = true, // 同字段多条错误是否合并
  });
  final double viewportTop;
  final double viewportHeight;
  final double contentExtent;
  final double stickyHeaderHeight;
  final double topPadding;
  final double alreadyVisibleRatio;
  final bool mergeSameField;

  static const ScrollTarget _noTarget = ScrollTarget(
    fieldKey: '',
    rawOffset: 0.0,
    offset: 0.0,
    clamped: false,
    reason: 'no-target',
  );

  static const ScrollTarget _badInput = ScrollTarget(
    fieldKey: '',
    rawOffset: 0.0,
    offset: 0.0,
    clamped: false,
    reason: 'bad-input',
  );

  /// 主入口：字段事实 + 原始错误 → 展示计划。
  FormErrorPlan plan(List<FieldMeta> fields, List<FieldError> errors) {
    // ---- 1. 净化字段元数据，并准备稳定排序（top 升序，平票按传入顺序）----
    final entries = <_MetaEntry>[];
    final byKey = <String, _MetaEntry>{};
    for (var i = 0; i < fields.length; i++) {
      final f = fields[i];
      final dirty = !f.top.isFinite || !f.height.isFinite || f.height < 0;
      final entry = _MetaEntry(
        meta: f,
        index: i,
        sortTop: dirty ? 0.0 : f.top,
        focusable: !dirty && f.canFocus,
      );
      entries.add(entry);
      // 同 key 重复传入了多个 meta 时保留第一个，保证确定性。
      byKey.putIfAbsent(f.key, () => entry);
    }
    final sorted = List<_MetaEntry>.of(entries)..sort((a, b) {
      final byTop = a.sortTop.compareTo(b.sortTop);
      return byTop != 0 ? byTop : a.index.compareTo(b.index);
    });

    // ---- 2. 净化错误：空 fieldKey 丢弃且不计入 rawErrorCount ----
    final kept = <FieldError>[
      for (final e in errors)
        if (e.fieldKey.isNotEmpty) e,
    ];
    final rawErrorCount = kept.length;

    // 按字段分组，保持错误到达顺序（LinkedHashMap 迭代顺序 = 插入顺序，确定）。
    final grouped = <String, List<FieldError>>{};
    final arrivalKeys = <String>[];
    for (final e in kept) {
      final bucket = grouped.putIfAbsent(e.fieldKey, () {
        arrivalKeys.add(e.fieldKey);
        return <FieldError>[];
      });
      bucket.add(e);
    }

    // ---- 3. 按布局顺序输出 issues / hiddenKeys ----
    final issues = <FieldIssue>[];
    final hiddenKeys = <String>[];
    final seenKeys = <String>{};

    for (final entry in sorted) {
      final bucket = grouped[entry.meta.key];
      if (bucket == null) continue;
      seenKeys.add(entry.meta.key);
      if (!entry.focusable) {
        hiddenKeys.add(entry.meta.key);
        continue;
      }
      issues.addAll(_issuesFor(entry.meta.key, bucket));
    }
    // 没有对应 FieldMeta 的错误字段：按错误到达顺序追加在已有隐藏项之后。
    for (final key in arrivalKeys) {
      if (seenKeys.contains(key)) continue;
      hiddenKeys.add(key);
    }

    // ---- 4. 汇总与首个错误（只从可见字段里选）----
    final hasBlocking = issues.any(
      (issue) => issue.severity == ErrorSeverity.blocking,
    );
    final firstErrorKey = issues.isEmpty ? null : issues.first.fieldKey;

    return FormErrorPlan(
      issues: List<FieldIssue>.unmodifiable(issues),
      hiddenKeys: List<String>.unmodifiable(hiddenKeys),
      firstErrorKey: firstErrorKey,
      scroll: _resolveScroll(firstErrorKey, byKey),
      hasBlocking: hasBlocking,
      totalErrors: issues.length,
      rawErrorCount: rawErrorCount,
    );
  }

  /// 同字段错误 → 展示条目。merge 模式只留严重度最高、平级取最先到达的一条。
  List<FieldIssue> _issuesFor(String key, List<FieldError> bucket) {
    if (mergeSameField) {
      var best = 0;
      for (var i = 1; i < bucket.length; i++) {
        // 严格大于才替换：平级保留先到达者，避免文案抖动。
        if (bucket[i].severity.value > bucket[best].severity.value) best = i;
      }
      final e = bucket[best];
      return <FieldIssue>[
        FieldIssue(
          fieldKey: key,
          code: e.code,
          severity: e.severity,
          droppedCount: bucket.length - 1,
          message: e.message,
          args: e.args,
        ),
      ];
    }
    final order = List<int>.generate(bucket.length, (i) => i)..sort((a, b) {
      final bySeverity = bucket[b].severity.value.compareTo(
        bucket[a].severity.value,
      );
      return bySeverity != 0 ? bySeverity : a.compareTo(b);
    });
    return <FieldIssue>[
      for (final i in order)
        FieldIssue(
          fieldKey: key,
          code: bucket[i].code,
          severity: bucket[i].severity,
          droppedCount: 0,
          message: bucket[i].message,
          args: bucket[i].args,
        ),
    ];
  }

  /// 求滚动目标。只处理首个可见错误字段；绝不退化为隐藏字段。
  ScrollTarget _resolveScroll(
    String? firstKey,
    Map<String, _MetaEntry> byKey,
  ) {
    // 脏视口：不滚，但其余结果照常。
    if (!viewportHeight.isFinite || viewportHeight <= 0) return _badInput;
    if (firstKey == null) return _noTarget;

    // issues 只可能来自可聚焦字段，byKey 必然命中。
    final entry = byKey[firstKey];
    if (entry == null) return _noTarget;
    final field = entry.meta;

    // 已经看得见就不滚：可见部分按有效视口（让开吸顶栏）计算，闭区间比较。
    final effectiveTop = viewportTop + stickyHeaderHeight;
    final effectiveBottom = viewportTop + viewportHeight;
    if (field.height > 0 && effectiveBottom > effectiveTop) {
      final visibleTop = math.max(field.top, effectiveTop);
      final visibleBottom = math.min(field.bottom, effectiveBottom);
      final visibleLen = math.max(0.0, visibleBottom - visibleTop);
      if (visibleLen / field.height >= alreadyVisibleRatio) {
        return ScrollTarget(
          fieldKey: firstKey,
          rawOffset: field.top - topPadding - stickyHeaderHeight,
          offset: 0.0,
          clamped: false,
          reason: 'already-visible',
        );
      }
    }

    // 让开吸顶栏：吸顶栏只盖一次，减一次即可。
    final raw = field.top - topPadding - stickyHeaderHeight;
    var offset = raw;
    if (offset < 0) offset = 0.0;
    if (contentExtent > 0) {
      final maxScroll = math.max(0.0, contentExtent - viewportHeight);
      if (offset > maxScroll) offset = maxScroll;
    }
    return ScrollTarget(
      fieldKey: firstKey,
      rawOffset: raw,
      offset: offset,
      clamped: offset != raw,
      reason: 'ok',
    );
  }
}

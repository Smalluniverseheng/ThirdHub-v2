// file: lib/core/render/render_guard.dart
import 'dart:collection';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

/// The kinds of widgets and paint operations that can require offscreen output.
enum RenderViolationKind {
  opacity,
  shaderMask,
  backdropFilter,
  imageFiltered,
  clipSaveLayer,
  customSaveLayer,
}

/// One statically discovered offscreen-composition risk.
@immutable
class RenderViolation {
  const RenderViolation({
    required this.kind,
    required this.widgetType,
    required this.depth,
    required this.note,
  });

  final RenderViolationKind kind;
  final String widgetType;
  final int depth;
  final String note;

  @override
  String toString() {
    return '${kind.name} | $widgetType | depth=$depth | $note';
  }
}

/// Exposes children of a custom widget without creating an Element or building it.
///
/// Static auditing cannot call arbitrary StatelessWidget.build or State.build
/// methods. Custom containers can implement this interface when their children
/// must be visible to [RenderGuard.audit].
abstract class RenderGuardStaticChildren {
  List<Widget> get renderGuardChildren;
}

/// Marks a CustomPainter whose paint implementation calls Canvas.saveLayer.
///
/// Dart cannot statically inspect an arbitrary paint method through a Widget.
/// Opting in with this marker makes that otherwise invisible operation
/// reportable. Painters without this marker are not claimed to be saveLayer-free.
mixin RenderGuardCustomSaveLayer on CustomPainter {}

/// Static Widget-tree auditing and a debug-only inline guard.
abstract class RenderGuard {
  const RenderGuard._();

  /// Walks the statically reachable Widget subtree, starting at depth zero.
  ///
  /// Single/multi-child render widgets, proxy widgets, common sliver/list
  /// containers, diagnostics children, and [RenderGuardStaticChildren] are
  /// traversed. No Element or RenderObject is created or read. A shared Widget
  /// instance is audited once per occurrence; only cycles on the current path
  /// are suppressed.
  static List<RenderViolation> audit(Widget root) {
    final violations = <RenderViolation>[];
    _visit(root, 0, violations, HashSet<Widget>.identity());
    return List<RenderViolation>.unmodifiable(violations);
  }

  /// Groups violations by kind and includes up to three distinct widget types.
  static String describe(List<RenderViolation> violations) {
    if (violations.isEmpty) {
      return 'RenderGuard：未发现可静态识别的离屏合成风险。';
    }

    final buffer = StringBuffer()
      ..write('RenderGuard：共发现 ${violations.length} 处离屏合成风险。');
    for (final kind in RenderViolationKind.values) {
      final matches = violations
          .where((violation) => violation.kind == kind)
          .toList(growable: false);
      if (matches.isEmpty) {
        continue;
      }
      final types = <String>[];
      for (final match in matches) {
        if (!types.contains(match.widgetType)) {
          types.add(match.widgetType);
        }
      }
      final visibleTypes = types.take(3).join('、');
      final suffix = types.length > 3 ? ' 等' : '';
      buffer
        ..write('\n')
        ..write(kind.name)
        ..write('：${matches.length} 处；')
        ..write(visibleTypes)
        ..write(suffix);
    }
    return buffer.toString();
  }

  static void _visit(
    Widget widget,
    int depth,
    List<RenderViolation> violations,
    Set<Widget> ancestors,
  ) {
    if (!ancestors.add(widget)) {
      return;
    }

    final widgetType = widget.runtimeType.toString();
    if (widget is Opacity) {
      violations.add(
        RenderViolation(
          kind: RenderViolationKind.opacity,
          widgetType: widgetType,
          depth: depth,
          note: 'Opacity 会为子树建立透明度合成；纯色背景可改用带 alpha 的颜色。',
        ),
      );
    } else if (widget is ShaderMask) {
      violations.add(
        RenderViolation(
          kind: RenderViolationKind.shaderMask,
          widgetType: widgetType,
          depth: depth,
          note: 'ShaderMask 会离屏合成；纯色 srcATop 蒙版可改用 ColorFiltered。',
        ),
      );
    } else if (widget is BackdropFilter) {
      violations.add(
        RenderViolation(
          kind: RenderViolationKind.backdropFilter,
          widgetType: widgetType,
          depth: depth,
          note: 'BackdropFilter 会实时读取并过滤背景；静态背景可改预渲染图。',
        ),
      );
    } else if (widget is ImageFiltered) {
      violations.add(
        RenderViolation(
          kind: RenderViolationKind.imageFiltered,
          widgetType: widgetType,
          depth: depth,
          note: 'ImageFiltered 会实时过滤子树；静态内容可改预渲染结果。',
        ),
      );
    } else if (_usesSaveLayerClip(widget)) {
      violations.add(
        RenderViolation(
          kind: RenderViolationKind.clipSaveLayer,
          widgetType: widgetType,
          depth: depth,
          note: 'antiAliasWithSaveLayer 会建立裁剪层；边界允许时改用 antiAlias。',
        ),
      );
    } else if (widget is CustomPaint && _hasMarkedSaveLayerPainter(widget)) {
      violations.add(
        RenderViolation(
          kind: RenderViolationKind.customSaveLayer,
          widgetType: widgetType,
          depth: depth,
          note: '已标记 painter 的 saveLayer；检查 paint，能直接绘制时移除离屏层。',
        ),
      );
    }

    for (final child in _staticChildrenOf(widget)) {
      _visit(child, depth + 1, violations, ancestors);
    }
    ancestors.remove(widget);
  }

  static bool _usesSaveLayerClip(Widget widget) {
    if (widget is ClipRect) {
      return widget.clipBehavior == Clip.antiAliasWithSaveLayer;
    }
    if (widget is ClipRRect) {
      return widget.clipBehavior == Clip.antiAliasWithSaveLayer;
    }
    if (widget is ClipOval) {
      return widget.clipBehavior == Clip.antiAliasWithSaveLayer;
    }
    if (widget is ClipPath) {
      return widget.clipBehavior == Clip.antiAliasWithSaveLayer;
    }
    if (widget is PhysicalModel) {
      return widget.clipBehavior == Clip.antiAliasWithSaveLayer;
    }
    if (widget is PhysicalShape) {
      return widget.clipBehavior == Clip.antiAliasWithSaveLayer;
    }
    return false;
  }

  static bool _hasMarkedSaveLayerPainter(CustomPaint widget) {
    return widget.painter is RenderGuardCustomSaveLayer ||
        widget.foregroundPainter is RenderGuardCustomSaveLayer;
  }

  static List<Widget> _staticChildrenOf(Widget widget) {
    if (widget is RenderGuardStaticChildren) {
      return (widget as RenderGuardStaticChildren).renderGuardChildren;
    }
    if (widget is MultiChildRenderObjectWidget) {
      return widget.children;
    }
    if (widget is SingleChildRenderObjectWidget) {
      final child = widget.child;
      return child == null ? const <Widget>[] : <Widget>[child];
    }
    if (widget is ProxyWidget) {
      return <Widget>[widget.child];
    }
    if (widget is Container) {
      final child = widget.child;
      return child == null ? const <Widget>[] : <Widget>[child];
    }
    if (widget is CustomScrollView) {
      return widget.slivers;
    }
    if (widget is ListView) {
      return _childrenFromDelegate(widget.childrenDelegate);
    }
    if (widget is GridView) {
      return _childrenFromDelegate(widget.childrenDelegate);
    }
    if (widget is SliverList) {
      return _childrenFromDelegate(widget.delegate);
    }
    if (widget is SliverGrid) {
      return _childrenFromDelegate(widget.delegate);
    }
    return _diagnosticChildrenOf(widget);
  }

  static List<Widget> _childrenFromDelegate(SliverChildDelegate delegate) {
    if (delegate is SliverChildListDelegate) {
      return delegate.children;
    }
    return const <Widget>[];
  }

  static List<Widget> _diagnosticChildrenOf(Widget widget) {
    final children = <Widget>[];
    final seen = HashSet<Widget>.identity();
    for (final node in widget.toDiagnosticsNode().getChildren()) {
      final value = node.value;
      if (value is Widget &&
          !identical(value, widget) &&
          seen.add(value)) {
        children.add(value);
      }
    }
    return children;
  }
}

/// Audits its child in debug builds without changing the widget hierarchy.
class RenderGuardWidget extends StatelessWidget {
  const RenderGuardWidget({
    super.key,
    required this.child,
  });

  final Widget child;

  @override
  Widget build(BuildContext context) {
    if (!kDebugMode) {
      return child;
    }
    assert(() {
      final violations = RenderGuard.audit(child);
      if (violations.isNotEmpty) {
        debugPrint(RenderGuard.describe(violations));
        for (final violation in violations) {
          debugPrint('RenderGuard: $violation');
        }
      }
      return true;
    }());
    return child;
  }
}

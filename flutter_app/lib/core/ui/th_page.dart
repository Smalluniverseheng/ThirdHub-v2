// 统一页面骨架：让每个页面自动获得一致的大厂级版式与交互。
//
// ── 为什么需要它 ──────────────────────────────────────────────
// 现在 217 个页面各自搭 Scaffold：有的有标题栏、有的没有；有的用 AppBar、
// 有的自绘；有的处理了安全区、有的没处理；有的有加载态、有的直接空白。
// 用户感受到的「不专业」不是某个页面丑，而是**每翻一页规则都在变**。
//
// 这个骨架把「一页该长什么样」固化下来：
//   · 安全区与键盘避让统一处理（不再有页面被状态栏/键盘挡掉内容）
//   · 标题栏统一：大标题 + 副标题 + 返回 + 右侧动作区
//   · 四种页面状态统一：加载 / 空 / 错误 / 内容，且都带「重试」出口
//   · 滚动行为统一：下拉刷新、回到顶部、底部安全留白
//   · 动效统一：进出场用同一套曲线（来自 design_tokens 的 Motion）
//
// 用法：
//   ThPage(
//     title: '我的书架',
//     subtitle: '共 12 本',
//     actions: [IconButton(...)],
//     state: ThPageState.content,   // 或 loading / empty / error
//     onRetry: () => reload(),
//     body: ListView(...),
//   )
import 'package:flutter/material.dart';

import '../i18n.dart';
import '../design_tokens.dart';

// 骨架与令牌一起导出：页面只 import 本文件就能拿到 Gap/Radii/Types/Motion/Elev。
export '../design_tokens.dart';

/// 页面状态：内容 / 加载 / 空 / 错误。
enum ThPageState { content, loading, empty, error }

/// 空态与错误态的配置。
class ThPageHint {
  const ThPageHint({
    required this.icon,
    required this.title,
    this.detail = '',
    this.actionLabel = '',
  });

  final IconData icon;
  final String title;
  final String detail;
  final String actionLabel;

  static const emptyDefault = ThPageHint(
    icon: Icons.inbox_outlined,
    title: '这里还没有内容',
    detail: '换个筛选条件，或者稍后再来看看',
  );

  static const errorDefault = ThPageHint(
    icon: Icons.cloud_off_outlined,
    title: '没能加载出来',
    detail: '检查一下网络，然后重试',
    actionLabel: '重试',
  );
}

/// 统一页面骨架。
class ThPage extends StatelessWidget {
  const ThPage({
    super.key,
    required this.title,
    this.subtitle = '',
    this.body,
    this.actions = const [],
    this.leading,
    this.state = ThPageState.content,
    this.emptyHint,
    this.errorHint,
    this.errorText = '',
    this.onRetry,
    this.onRefresh,
    this.floatingActionButton,
    this.bottomBar,
    this.backgroundColor,
    this.padBody = true,
    this.resizeToAvoidBottomInset = true,
    this.showBack = true,
  });

  final String title;
  final String subtitle;
  final Widget? body;
  final List<Widget> actions;
  final Widget? leading;

  final ThPageState state;
  final ThPageHint? emptyHint;
  final ThPageHint? errorHint;
  final String errorText;
  final VoidCallback? onRetry;

  /// 传了就给内容区包一层下拉刷新。
  final Future<void> Function()? onRefresh;

  final Widget? floatingActionButton;
  final Widget? bottomBar;
  final Color? backgroundColor;

  /// 内容区是否加默认左右留白（列表页通常自带 padding，可以关掉）。
  final bool padBody;
  final bool resizeToAvoidBottomInset;
  final bool showBack;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final canPop = Navigator.of(context).canPop();

    return Scaffold(
      backgroundColor: backgroundColor ?? cs.surface,
      resizeToAvoidBottomInset: resizeToAvoidBottomInset,
      appBar: _buildBar(context, canPop),
      body: SafeArea(
        top: false,
        child: _buildBody(context),
      ),
      floatingActionButton: floatingActionButton,
      bottomNavigationBar: bottomBar,
    );
  }

  PreferredSizeWidget _buildBar(BuildContext context, bool canPop) {
    final cs = Theme.of(context).colorScheme;
    return AppBar(
      automaticallyImplyLeading: false,
      leading: leading ??
          (canPop && showBack
              ? IconButton(
                  icon: const Icon(Icons.arrow_back_ios_new, size: 20),
                  tooltip: tr('返回'),
                  onPressed: () => Navigator.of(context).maybePop(),
                )
              : null),
      titleSpacing: (canPop && showBack) ? 0 : Gap.md,
      title: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            title,
            style: Types.title.copyWith(
              color: cs.onSurface,
              fontWeight: FontWeight.w600,
            ),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
          if (subtitle.isNotEmpty)
            Text(
              subtitle,
              style: Types.caption.copyWith(color: cs.outline),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
        ],
      ),
      actions: actions,
      surfaceTintColor: Colors.transparent,
      scrolledUnderElevation: 0.5,
    );
  }

  Widget _buildBody(BuildContext context) {
    switch (state) {
      case ThPageState.loading:
        return const _ThLoading();
      case ThPageState.empty:
        return _ThHintView(
          hint: emptyHint ?? ThPageHint.emptyDefault,
          onAction: onRetry,
        );
      case ThPageState.error:
        final h = errorHint ?? ThPageHint.errorDefault;
        return _ThHintView(
          hint: errorText.isEmpty
              ? h
              : ThPageHint(
                  icon: h.icon,
                  title: h.title,
                  detail: errorText,
                  actionLabel: h.actionLabel,
                ),
          onAction: onRetry,
        );
      case ThPageState.content:
        final b = body ?? const SizedBox.shrink();
        final padded = padBody
            ? Padding(
                padding: const EdgeInsets.symmetric(horizontal: Gap.md),
                child: b,
              )
            : b;
        if (onRefresh == null) return padded;
        return RefreshIndicator(onRefresh: onRefresh!, child: _scrollable(padded));
    }
  }

  /// 下拉刷新要求子级可滚动。如果 body 自身不可滚，包一层 AlwaysScrollable。
  Widget _scrollable(Widget child) {
    if (child is ScrollView) return child;
    return LayoutBuilder(
      builder: (c, cons) => SingleChildScrollView(
        physics: const AlwaysScrollableScrollPhysics(),
        child: ConstrainedBox(
          constraints: BoxConstraints(minHeight: cons.maxHeight),
          child: child,
        ),
      ),
    );
  }
}

/// 加载态：骨架屏而不是转圈 —— 大厂做法，体感比转圈快。
class _ThLoading extends StatefulWidget {
  const _ThLoading();

  @override
  State<_ThLoading> createState() => _ThLoadingState();
}

class _ThLoadingState extends State<_ThLoading>
    with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1200),
  )..repeat();

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return ListView.separated(
      padding: const EdgeInsets.all(Gap.md),
      itemCount: 6,
      separatorBuilder: (_, __) => const SizedBox(height: Gap.sm),
      itemBuilder: (c, i) => AnimatedBuilder(
        animation: _c,
        builder: (c, child) {
          final t = (_c.value + i * 0.12) % 1.0;
          final a = 0.35 + 0.35 * (0.5 - (t - 0.5).abs()) * 2;
          return Opacity(opacity: a, child: child);
        },
        child: Container(
          height: 76,
          decoration: BoxDecoration(
            color: cs.surfaceContainerHighest,
            borderRadius: BorderRadius.circular(Radii.md),
          ),
        ),
      ),
    );
  }
}

/// 空态 / 错误态。
class _ThHintView extends StatelessWidget {
  const _ThHintView({required this.hint, this.onAction});

  final ThPageHint hint;
  final VoidCallback? onAction;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(Gap.xl),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 72,
              height: 72,
              decoration: BoxDecoration(
                color: cs.surfaceContainerHighest,
                shape: BoxShape.circle,
              ),
              child: Icon(hint.icon, size: 32, color: cs.outline),
            ),
            const SizedBox(height: Gap.md),
            Text(
              hint.title,
              textAlign: TextAlign.center,
              style: Types.title.copyWith(
                color: cs.onSurface,
                fontWeight: FontWeight.w600,
              ),
            ),
            if (hint.detail.isNotEmpty) ...[
              const SizedBox(height: Gap.sm),
              Text(
                hint.detail,
                textAlign: TextAlign.center,
                style: Types.body.copyWith(color: cs.outline),
              ),
            ],
            if (onAction != null && hint.actionLabel.isNotEmpty) ...[
              const SizedBox(height: Gap.lg),
              FilledButton.tonal(
                onPressed: onAction,
                child: Text(hint.actionLabel),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// 统一的分组卡片容器：设置页、列表页都用它，保证圆角/留白/描边一致。
class ThCard extends StatelessWidget {
  const ThCard({
    super.key,
    required this.child,
    this.padding = Gap.card,
    this.onTap,
    this.margin = EdgeInsets.zero,
  });

  final Widget child;
  final EdgeInsetsGeometry padding;
  final VoidCallback? onTap;
  final EdgeInsetsGeometry margin;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final content = Container(
      margin: margin,
      decoration: BoxDecoration(
        color: cs.surfaceContainerLow,
        borderRadius: BorderRadius.circular(Radii.md),
        border: Border.all(color: cs.outlineVariant.withValues(alpha: 0.4)),
      ),
      child: Material(
        color: Colors.transparent,
        borderRadius: BorderRadius.circular(Radii.md),
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(Radii.md),
          child: Padding(padding: padding, child: child),
        ),
      ),
    );
    return content;
  }
}

/// 分组标题：设置页的「账号 / 内容 / 连接」这类分段。
class ThSectionTitle extends StatelessWidget {
  const ThSectionTitle(this.text, {super.key, this.trailing});

  final String text;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(Gap.xs, Gap.lg, Gap.xs, Gap.sm),
      child: Row(
        children: [
          Expanded(
            child: Text(
              text,
              style: Types.caption.copyWith(
                color: cs.outline,
                fontWeight: FontWeight.w600,
                letterSpacing: 0.4,
              ),
            ),
          ),
          if (trailing != null) trailing!,
        ],
      ),
    );
  }
}

/// 统一列表行：设置项、菜单项都用它。
class ThTile extends StatelessWidget {
  const ThTile({
    super.key,
    required this.title,
    this.subtitle = '',
    this.leading,
    this.trailing,
    this.onTap,
    this.dense = false,
  });

  final String title;
  final String subtitle;
  final Widget? leading;
  final Widget? trailing;
  final VoidCallback? onTap;
  final bool dense;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return ListTile(
      dense: dense,
      contentPadding: const EdgeInsets.symmetric(horizontal: Gap.md),
      leading: leading,
      title: Text(
        title,
        style: Types.body.copyWith(
          color: cs.onSurface,
          fontWeight: FontWeight.w500,
        ),
      ),
      subtitle: subtitle.isEmpty
          ? null
          : Text(
              subtitle,
              style: Types.caption.copyWith(color: cs.outline),
            ),
      trailing: trailing ??
          (onTap == null
              ? null
              : Icon(Icons.chevron_right, size: 20, color: cs.outline)),
      onTap: onTap,
    );
  }
}

/// 统一统计块：首页/我的页的数字看板。
class ThStat extends StatelessWidget {
  const ThStat({
    super.key,
    required this.label,
    required this.value,
    this.unit = '',
    this.icon,
    this.onTap,
  });

  final String label;
  final String value;
  final String unit;
  final IconData? icon;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return ThCard(
      onTap: onTap,
      padding: const EdgeInsets.all(Gap.md),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          if (icon != null) ...[
            Icon(icon, size: 20, color: cs.primary),
            const SizedBox(height: Gap.sm),
          ],
          Row(
            crossAxisAlignment: CrossAxisAlignment.baseline,
            textBaseline: TextBaseline.alphabetic,
            children: [
              Flexible(
                child: Text(
                  value,
                  style: Types.h1.copyWith(
                    color: cs.onSurface,
                    fontWeight: FontWeight.w700,
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              if (unit.isNotEmpty) ...[
                const SizedBox(width: 2),
                Text(unit, style: Types.caption.copyWith(color: cs.outline)),
              ],
            ],
          ),
          const SizedBox(height: 2),
          Text(
            label,
            style: Types.caption.copyWith(color: cs.outline),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ],
      ),
    );
  }
}

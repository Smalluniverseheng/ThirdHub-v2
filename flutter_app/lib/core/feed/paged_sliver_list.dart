// file: lib/core/feed/paged_sliver_list.dart
import '../i18n.dart';
import 'dart:async';

import 'package:flutter/material.dart';

import 'paged_controller.dart';

/// 单条 item 的构建函数（index 是列表内下标，不是页内下标）。
typedef PagedItemWidgetBuilder<T> = Widget Function(
  BuildContext context,
  T item,
  int index,
);

/// 把 [PagedController] 接到 `CustomScrollView` 里的 SliverList 封装。
///
/// 预取靠 `itemBuilder` 的构建次数触发（倒数第 [prefetchThreshold] 项被构建即视为"接近可见"），
/// 不监听 ScrollController：滚动监听拿不到"是否真的会被布局"，且嵌套/横向列表里容易失效。
class PagedSliverList<T> extends StatefulWidget {
  const PagedSliverList({
    super.key,
    required this.controller,
    required this.itemBuilder,
    this.prefetchThreshold = 5,
    this.errorBuilder,
    this.endBuilder,
  });

  final PagedController<T> controller;
  final PagedItemWidgetBuilder<T> itemBuilder;

  /// 倒数第几项被构建时触发 loadMore。
  final int prefetchThreshold;

  /// 自定义错误条目（默认是一个重试按钮）。
  final WidgetBuilder? errorBuilder;

  /// 自定义"到底了"条目。
  final WidgetBuilder? endBuilder;

  @override
  State<PagedSliverList<T>> createState() => _PagedSliverListState<T>();
}

class _PagedSliverListState<T> extends State<PagedSliverList<T>> {
  bool _prefetchScheduled = false;

  /// 构建期不能直接改状态（会 setState during build），延到微任务里发。
  void _scheduleLoadMore() {
    if (_prefetchScheduled) {
      return;
    }
    _prefetchScheduled = true;
    scheduleMicrotask(() {
      _prefetchScheduled = false;
      if (!mounted) {
        return;
      }
      unawaited(widget.controller.loadMore());
    });
  }

  Widget? _buildFooter(BuildContext context, PagedSnapshot<T> snapshot) {
    if (snapshot.status == PagedStatus.error) {
      final WidgetBuilder? custom = widget.errorBuilder;
      if (custom != null) {
        return custom(context);
      }
      return _RetryTile(
        message: '加载失败，点击重试',
        onRetry: () => unawaited(widget.controller.loadMore()),
      );
    }
    if (snapshot.status == PagedStatus.end || !snapshot.hasMore) {
      final WidgetBuilder? custom = widget.endBuilder;
      if (custom != null) {
        return custom(context);
      }
      return const _EndTile();
    }
    if (snapshot.status == PagedStatus.loadingMore) {
      return const _LoadingTile();
    }
    return null;
  }

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<PagedSnapshot<T>>(
      stream: widget.controller.stream,
      initialData: widget.controller.snapshot,
      builder: (
        BuildContext context,
        AsyncSnapshot<PagedSnapshot<T>> asyncSnapshot,
      ) {
        final PagedSnapshot<T> snapshot =
            asyncSnapshot.data ?? widget.controller.snapshot;
        final List<T> items = snapshot.items;
        final Widget? footer = _buildFooter(context, snapshot);

        if (items.isEmpty) {
          // 空列表：只有错误态才渲染重试入口，其余（idle / loadingFirst）一律不渲染条目。
          if (snapshot.status == PagedStatus.error && footer != null) {
            return SliverToBoxAdapter(child: footer);
          }
          return const SliverToBoxAdapter(child: SizedBox.shrink());
        }

        final bool canPrefetch = snapshot.hasMore &&
            snapshot.status != PagedStatus.error &&
            snapshot.status != PagedStatus.end;
        final int threshold = widget.prefetchThreshold;

        return SliverList(
          delegate: SliverChildBuilderDelegate(
            (BuildContext context, int index) {
              if (index >= items.length) {
                return footer ?? const SizedBox.shrink();
              }
              if (canPrefetch && index >= items.length - threshold) {
                _scheduleLoadMore();
              }
              return widget.itemBuilder(context, items[index], index);
            },
            childCount: items.length + (footer == null ? 0 : 1),
          ),
        );
      },
    );
  }
}

class _RetryTile extends StatelessWidget {
  const _RetryTile({required this.message, required this.onRetry});

  final String message;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 16),
      child: Center(
        child: TextButton(
          onPressed: onRetry,
          child: Text(message),
        ),
      ),
    );
  }
}

class _EndTile extends StatelessWidget {
  const _EndTile();

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 20),
      child: Center(
        child: Text(tr('— 到底了 —'),
            style: const TextStyle(fontSize: 12)),
      ),
    );
  }
}

class _LoadingTile extends StatelessWidget {
  const _LoadingTile();

  @override
  Widget build(BuildContext context) {
    return const Padding(
      padding: EdgeInsets.symmetric(vertical: 16),
      child: Center(
        child: SizedBox(
          width: 18,
          height: 18,
          child: CircularProgressIndicator(strokeWidth: 2),
        ),
      ),
    );
  }
}

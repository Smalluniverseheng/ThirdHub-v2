// file: lib/core/image/stream_binding.dart

/// 一次绑定的句柄。dispose 必须幂等。
abstract class StreamBinding {
  bool get isAttached;
  bool get isDisposed;

  /// 已注册但还没退订的 listener 数（正常恒 0 或 1）。
  int get liveListeners;
  void dispose();

  /// 当前仍持有该绑定的引用数。
  int get refCount;

  /// 最近一次 attach / 复用时由调用方传入的时刻。
  int get lastUsedMs;

  /// 首次注册时刻；minRetainMs 保留期从它起算。
  int get attachedAtMs;

  /// 引用归零但仍在保留期内时为 true。
  bool get pendingDetach;

  /// 绑定键（同一 key 只允许一个 listener）。
  Object get streamKey;

  /// 私有淡入状态机的查询入口；只认传入的 nowMs。
  double alphaAt(int nowMs);
  int? get fadeStartedAtMs;
  Object? get imageKey;
  String get state;
}

/// 真实 ImageStream 的最小抽象；生产代码用一个薄适配器实现它。
abstract class ImageStreamLike {
  void addListener(ImageListenerLike listener);
  void removeListener(ImageListenerLike listener);
}

/// listener 标记接口。
abstract class ImageListenerLike {}

/// 适配器把真实 ImageStream 的三种事件转发到这个接口。
abstract class StreamEventSink extends ImageListenerLike {
  void handleChunk({int? frameCount});
  void handleImage({required Object imageKey, required int nowMs});
  void handleError({required Object error});
}

/// 三个回调由调用方提供，绑定器只负责"何时调、调几次、什么时候不再调"。
class StreamCallbacks {
  const StreamCallbacks({
    required this.onChunk,
    required this.onImage,
    required this.onError,
  });

  /// 渐进帧。frameCount 为 null 表示"这还不是成品"。
  final void Function({int? frameCount}) onChunk;

  /// 成品帧。imageKey 用来做"同一张图"判定；nowMs 是第一帧可画时刻。
  final void Function({required Object imageKey, required int nowMs}) onImage;
  final void Function({required Object error}) onError;
}

enum _Phase { placeholder, blur, decoded, ready, failed }

/// 与 FadeInPolicy 等价的私有五态状态机，不依赖任何外部包。
class _FadeMachine {
  static const int fadeDurationMs = 180;

  _Phase _phase = _Phase.placeholder;
  int? _startMs;
  Object? _imageKey;

  int? get startMs => _startMs;
  Object? get imageKey => _imageKey;
  bool get isFailed => _phase == _Phase.failed;

  String get label {
    switch (_phase) {
      case _Phase.placeholder:
        return 'placeholder';
      case _Phase.blur:
        return 'blur';
      case _Phase.decoded:
        return 'decoded';
      case _Phase.ready:
        return 'ready';
      case _Phase.failed:
        return 'failed';
    }
  }

  void chunk() {
    if (_phase == _Phase.failed) return;
    if (_phase == _Phase.placeholder) _phase = _Phase.blur;
  }

  void image({required Object imageKey, required int nowMs}) {
    if (_phase == _Phase.failed) return;
    if (_imageKey == imageKey && _startMs != null) return;
    _imageKey = imageKey;
    _startMs = nowMs;
    _phase = _Phase.decoded;
  }

  void error() {
    _phase = _Phase.failed;
  }

  double alphaAt(int nowMs) {
    final int? start = _startMs;
    if (_phase == _Phase.failed || start == null) return 0.0;
    if (nowMs <= start) return 0.0;
    final int elapsed = nowMs - start;
    if (elapsed >= fadeDurationMs) {
      if (_phase == _Phase.decoded) _phase = _Phase.ready;
      return 1.0;
    }
    return elapsed / fadeDurationMs;
  }
}

class _BindingImpl implements StreamBinding, StreamEventSink {
  _BindingImpl({
    required this.owner,
    required this.streamKey,
    required ImageStreamLike stream,
    required StreamCallbacks callbacks,
    required int nowMs,
  })  : _stream = stream,
        _callbacks = callbacks,
        attachedAtMs = nowMs,
        lastUsedMs = nowMs,
        _refCount = 1,
        _attached = true;

  final StreamBinder owner;

  @override
  final Object streamKey;
  @override
  final int attachedAtMs;
  @override
  int lastUsedMs;

  int _refCount;
  bool _attached;
  bool _disposed = false;
  bool _pendingDetach = false;
  ImageStreamLike? _stream;
  StreamCallbacks? _callbacks;
  final _FadeMachine _fade = _FadeMachine();

  @override
  bool get isAttached => _attached;
  @override
  bool get isDisposed => _disposed;
  @override
  int get liveListeners => _attached ? 1 : 0;
  @override
  int get refCount => _refCount;
  @override
  bool get pendingDetach => _pendingDetach;
  @override
  double alphaAt(int nowMs) => _fade.alphaAt(nowMs);
  @override
  int? get fadeStartedAtMs => _fade.startMs;
  @override
  Object? get imageKey => _fade.imageKey;
  @override
  String get state => _fade.label;

  bool get _canDeliver => _attached && !_disposed && _callbacks != null;

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    owner._disposeBinding(this);
  }

  @override
  void handleChunk({int? frameCount}) {
    if (!_canDeliver || _fade.isFailed) return;
    _fade.chunk();
    _callbacks!.onChunk(frameCount: frameCount);
  }

  @override
  void handleImage({required Object imageKey, required int nowMs}) {
    if (!_canDeliver || _fade.isFailed) return;
    _fade.image(imageKey: imageKey, nowMs: nowMs);
    _callbacks!.onImage(imageKey: imageKey, nowMs: nowMs);
  }

  @override
  void handleError({required Object error}) {
    if (!_canDeliver || _fade.isFailed) return;
    _fade.error();
    _callbacks!.onError(error: error);
  }
}

/// binder.dispose() 之后 attach 返回的句柄：不持有 listener，幂等。
class _DeadBinding implements StreamBinding {
  const _DeadBinding(this.streamKey);

  @override
  final Object streamKey;
  @override
  bool get isAttached => false;
  @override
  bool get isDisposed => true;
  @override
  int get liveListeners => 0;
  @override
  void dispose() {}
  @override
  int get refCount => 0;
  @override
  int get lastUsedMs => 0;
  @override
  int get attachedAtMs => 0;
  @override
  bool get pendingDetach => false;
  @override
  double alphaAt(int nowMs) => 0.0;
  @override
  int? get fadeStartedAtMs => null;
  @override
  Object? get imageKey => null;
  @override
  String get state => 'unavailable';
}

class StreamBinder {
  StreamBinder({
    required this.maxLiveBindings,
    required this.minRetainMs,
  });

  /// 同时允许挂着的绑定数上限；超了驱逐最久未用的一个（并真退订）。
  final int maxLiveBindings;

  /// 淡入起算后至少保留多久才允许退订。
  final int minRetainMs;

  final Map<Object, _BindingImpl> _bindings = <Object, _BindingImpl>{};
  bool _disposed = false;
  int _totalAttaches = 0;
  int _totalReuses = 0;
  int _totalDetaches = 0;
  int _totalEvictions = 0;
  int _ignoredReleases = 0;

  int get liveCount => _bindings.length;
  int get totalAttaches => _totalAttaches;
  int get totalReuses => _totalReuses;
  int get totalDetaches => _totalDetaches;
  int get totalEvictions => _totalEvictions;
  int get ignoredReleases => _ignoredReleases;

  int get pendingDetachCount {
    int count = 0;
    for (final _BindingImpl binding in _bindings.values) {
      if (binding._pendingDetach) count += 1;
    }
    return count;
  }

  StreamBinding attach({
    required Object streamKey,
    required ImageStreamLike stream,
    required StreamCallbacks callbacks,
    required int nowMs,
  }) {
    if (_disposed) return _DeadBinding(streamKey);

    final _BindingImpl? existing = _bindings[streamKey];
    if (existing != null) {
      existing._refCount += 1;
      existing.lastUsedMs = nowMs;
      existing._pendingDetach = false;
      existing._callbacks = callbacks;
      _totalAttaches += 1;
      _totalReuses += 1;
      return existing;
    }

    _enforceCapacity();

    final _BindingImpl binding = _BindingImpl(
      owner: this,
      streamKey: streamKey,
      stream: stream,
      callbacks: callbacks,
      nowMs: nowMs,
    );
    stream.addListener(binding);
    _bindings[streamKey] = binding;
    _totalAttaches += 1;
    return binding;
  }

  void release(StreamBinding binding, {required int nowMs}) {
    if (_disposed) {
      _ignoredReleases += 1;
      return;
    }
    if (binding is! _BindingImpl ||
        binding.owner != this ||
        binding._disposed ||
        !binding._attached ||
        binding._refCount <= 0) {
      _ignoredReleases += 1;
      return;
    }

    binding._refCount -= 1;
    if (binding._refCount > 0) return;

    if (nowMs - binding.attachedAtMs >= minRetainMs) {
      _detach(binding, eviction: false);
    } else {
      binding._pendingDetach = true;
    }
  }

  int sweep({required int nowMs}) {
    if (_disposed) return 0;

    int unsubscribes = 0;
    for (final _BindingImpl binding in _bindings.values.toList()) {
      if (!binding._pendingDetach || binding._refCount != 0) continue;
      if (nowMs - binding.attachedAtMs < minRetainMs) continue;
      _detach(binding, eviction: false);
      unsubscribes += 1;
    }

    final int evictionsBefore = _totalEvictions;
    _enforceCapacity();
    unsubscribes += _totalEvictions - evictionsBefore;
    return unsubscribes;
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    for (final _BindingImpl binding in _bindings.values.toList()) {
      _detach(binding, eviction: false);
      binding._disposed = true;
    }
    _bindings.clear();
  }

  void _disposeBinding(_BindingImpl binding) {
    if (_bindings[binding.streamKey] == binding || binding._attached) {
      _detach(binding, eviction: false);
    } else {
      binding._refCount = 0;
      binding._pendingDetach = false;
    }
    binding._disposed = true;
  }

  void _detach(_BindingImpl binding, {required bool eviction}) {
    if (binding._attached) {
      binding._stream?.removeListener(binding);
      binding._attached = false;
      if (!eviction) _totalDetaches += 1;
    }
    binding._pendingDetach = false;
    binding._refCount = 0;
    binding._stream = null;
    binding._callbacks = null;
    if (_bindings[binding.streamKey] == binding) {
      _bindings.remove(binding.streamKey);
    }
  }

  void _enforceCapacity() {
    if (maxLiveBindings <= 0) return;
    while (_bindings.length >= maxLiveBindings) {
      final _BindingImpl? victim = _pickVictim();
      if (victim == null) return;
      _detach(victim, eviction: true);
      _totalEvictions += 1;
    }
  }

  /// 只看 lastUsedMs、streamKey.toString()，最后用 identityHashCode 兜底，
  /// 结果不依赖 Map 迭代顺序。
  _BindingImpl? _pickVictim() {
    // 只有"单持有者"(refCount <= 1)才是可牺牲的：refCount >= 2 说明调用方
    // 显式持了多份，驱逐它等于让其中一份句柄静默失效。
    // 优先挑已经没人用的(refCount == 0)，没有才退到单持有者。
    _BindingImpl? idle;
    _BindingImpl? single;
    for (final _BindingImpl candidate in _bindings.values) {
      if (!candidate._attached) continue;
      if (candidate._refCount > 1) continue;
      if (candidate._refCount == 0) {
        if (idle == null || _isOlder(candidate, idle)) idle = candidate;
      } else {
        if (single == null || _isOlder(candidate, single)) single = candidate;
      }
    }
    return idle ?? single;
  }

  bool _isOlder(_BindingImpl a, _BindingImpl b) {
    if (a.lastUsedMs != b.lastUsedMs) return a.lastUsedMs < b.lastUsedMs;
    final int byKey = a.streamKey.toString().compareTo(b.streamKey.toString());
    if (byKey != 0) return byKey < 0;
    return identityHashCode(a.streamKey) < identityHashCode(b.streamKey);
  }
}

// file: lib/core/list/extent_estimator.dart

enum ItemKind { text, image, video, unknown }

class ExtentSpec {
  const ExtentSpec({
    this.alpha = 0.25,
    this.minHeight = 24.0,
    this.maxHeight = 800.0,
    this.minSamples = 2,
  });

  final double alpha;
  final double minHeight;
  final double maxHeight;
  final int minSamples;
}

class ExtentStats {
  const ExtentStats({
    required this.total,
    required this.measured,
    required this.meanAbsError,
    required this.rejected,
  });

  final int total;
  final int measured;
  final double meanAbsError;
  final int rejected;
}

class ExtentEstimator {
  ExtentEstimator({
    required this.spec,
    required Map<ItemKind, double> initial,
    required List<ItemKind> kinds,
  })  : kinds = List<ItemKind>.unmodifiable(kinds),
        _alpha = (spec.alpha > 0 && spec.alpha <= 1) ? spec.alpha : 0.25 {
    final double fallback =
        _clampInitial(initial[ItemKind.unknown] ?? spec.minHeight);
    for (final ItemKind kind in ItemKind.values) {
      final double? raw = initial[kind];
      _base[kind] = raw == null ? fallback : _clampInitial(raw);
      _samples[kind] = 0;
    }
  }

  final ExtentSpec spec;
  final List<ItemKind> kinds;

  final double _alpha;
  final Map<ItemKind, double> _base = <ItemKind, double>{};
  final Map<ItemKind, int> _samples = <ItemKind, int>{};
  final Map<int, double> _measured = <int, double>{};
  List<double>? _prefix;
  int _rejected = 0;

  double _clampInitial(double value) {
    if (!(value > 0)) {
      return spec.minHeight;
    }
    if (value < spec.minHeight) {
      return spec.minHeight;
    }
    if (value > spec.maxHeight) {
      return spec.maxHeight;
    }
    return value;
  }

  double _clampEstimate(double value) {
    if (!(value > 0)) {
      return spec.minHeight;
    }
    if (value < spec.minHeight) {
      return spec.minHeight;
    }
    if (value > spec.maxHeight) {
      return spec.maxHeight;
    }
    return value;
  }

  void _ensurePrefix() {
    if (_prefix != null) {
      return;
    }
    final int n = kinds.length;
    final List<double> prefix = List<double>.filled(n + 1, 0.0);
    for (int i = 0; i < n; i++) {
      prefix[i + 1] = prefix[i] + _base[kinds[i]]!;
    }
    _prefix = prefix;
  }

  double record(int index, ItemKind kind, double measuredHeight) {
    if (index < 0 || index >= kinds.length) {
      _rejected++;
      return 0.0;
    }
    if (!(measuredHeight > 0) ||
        measuredHeight.isNaN ||
        measuredHeight.isInfinite) {
      _rejected++;
      return 0.0;
    }
    if (kind != kinds[index]) {
      _rejected++;
      return 0.0;
    }

    final double oldValue = _base[kind]!;
    final int newCount = (_samples[kind] ?? 0) + 1;
    _samples[kind] = newCount;

    final double adopted;
    if (newCount == 1 || newCount < spec.minSamples) {
      adopted = measuredHeight;
    } else {
      adopted = oldValue + _alpha * (measuredHeight - oldValue);
    }
    final double newValue = _clampEstimate(adopted);

    _base[kind] = newValue;
    _measured[index] = measuredHeight;
    _prefix = null;
    return newValue - oldValue;
  }

  double baseOf(ItemKind kind) {
    return _base[kind] ?? spec.minHeight;
  }

  double offsetOf(int index) {
    if (index < 0 || index > kinds.length) {
      throw RangeError.range(index, 0, kinds.length, 'index');
    }
    _ensurePrefix();
    return _prefix![index];
  }

  double get totalExtent {
    return offsetOf(kinds.length);
  }

  int indexAt(double offset) {
    final int n = kinds.length;
    if (n == 0) {
      return -1;
    }
    if (offset.isNaN || offset <= 0) {
      return 0;
    }

    _ensurePrefix();
    final List<double> prefix = _prefix!;
    if (offset >= prefix[n]) {
      return n - 1;
    }

    int low = 0;
    int high = n - 1;
    while (low < high) {
      final int mid = low + ((high - low + 1) >> 1);
      if (prefix[mid] <= offset) {
        low = mid;
      } else {
        high = mid - 1;
      }
    }
    return low;
  }

  double driftRatio() {
    if (_measured.isEmpty) {
      return 0.0;
    }
    double absoluteError = 0.0;
    double measuredTotal = 0.0;
    _measured.forEach((int index, double measuredHeight) {
      final double estimated = _base[kinds[index]]!;
      absoluteError += (estimated - measuredHeight).abs();
      measuredTotal += measuredHeight;
    });
    if (!(measuredTotal > 0)) {
      return 0.0;
    }
    final double ratio = absoluteError / measuredTotal;
    return ratio.isFinite ? ratio : 0.0;
  }

  ExtentStats get stats {
    double absoluteError = 0.0;
    _measured.forEach((int index, double measuredHeight) {
      final double estimated = _base[kinds[index]]!;
      absoluteError += (estimated - measuredHeight).abs();
    });
    final int measuredCount = _measured.length;
    return ExtentStats(
      total: kinds.length,
      measured: measuredCount,
      meanAbsError: measuredCount == 0 ? 0.0 : absoluteError / measuredCount,
      rejected: _rejected,
    );
  }
}

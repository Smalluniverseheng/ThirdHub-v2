// file: lib/core/input/range_slider_solver.dart
import 'dart:math' as math;

/// Which end of a two-thumb range is being manipulated.
enum Thumb { low, high }

/// Immutable description of the track, value domain and snapping rules.
class RangeSpec {
  const RangeSpec({
    required this.min,
    required this.max,
    required this.step,
    required this.minSpacing,
    required this.trackPx,
    this.logarithmic = false,
  });

  final double min;
  final double max;
  final double step;
  final double minSpacing;
  final int trackPx;
  final bool logarithmic;

  double get span => max - min;

  bool get isValid {
    if (!min.isFinite || !max.isFinite) return false;
    if (!step.isFinite || !minSpacing.isFinite) return false;
    if (min >= max) return false;
    if (step <= 0) return false;
    if (minSpacing < 0) return false;
    if (trackPx <= 0) return false;
    return true;
  }

  /// True when minSpacing can actually be enforced.
  bool get spacingEnforced => isValid && minSpacing <= span;

  /// Logarithmic mapping only makes sense for a strictly positive minimum.
  bool get logActive => isValid && logarithmic && min > 0;

  @override
  String toString() =>
      'RangeSpec(min: $min, max: $max, step: $step, '
      'minSpacing: $minSpacing, trackPx: $trackPx, '
      'logarithmic: $logarithmic)';
}

/// Immutable pair of thumb values. Always ordered as low <= high.
class RangeState {
  const RangeState({required this.low, required this.high});

  final double low;
  final double high;

  RangeState copyWith({double? low, double? high}) {
    return RangeState(low: low ?? this.low, high: high ?? this.high);
  }

  @override
  bool operator ==(Object other) {
    return identical(this, other) ||
        (other is RangeState && other.low == low && other.high == high);
  }

  @override
  int get hashCode => Object.hash(low, high);

  @override
  String toString() => 'RangeState(low: $low, high: $high)';
}

/// Result of one drag or one keyboard step.
class RangeResult {
  RangeResult({
    required this.state,
    required this.swapped,
    required this.clamped,
    required this.snapped,
    required List<String> notes,
  }) : notes = List<String>.unmodifiable(notes);

  final RangeState state;
  final bool swapped;
  final bool clamped;
  final bool snapped;
  final List<String> notes;

  @override
  bool operator ==(Object other) {
    return identical(this, other) ||
        (other is RangeResult &&
            other.state == state &&
            other.swapped == swapped &&
            other.clamped == clamped &&
            other.snapped == snapped &&
            _sameStrings(other.notes, notes));
  }

  @override
  int get hashCode => Object.hash(state, swapped, clamped, snapped,
      Object.hashAll(notes));

  @override
  String toString() =>
      'RangeResult(state: $state, swapped: $swapped, clamped: $clamped, '
      'snapped: $snapped, notes: $notes)';
}

bool _sameStrings(List<String> a, List<String> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// Avoids num return types from clamp/min/max and keeps non-finite input safe.
double _clampD(double value, double lo, double hi) {
  if (value.isNaN) return lo;
  if (value == double.infinity) return hi;
  if (value == double.negativeInfinity) return lo;
  if (value < lo) return lo;
  if (value > hi) return hi;
  return value;
}

/// Pure, immutable solver. All domain decisions happen in the value domain;
/// the pixel domain only maps a ratio t in [0, 1] back and forth.
class RangeSliderSolver {
  const RangeSliderSolver(this.spec);

  final RangeSpec spec;

  String? get invalidReason {
    if (!spec.min.isFinite) return 'min is not finite';
    if (!spec.max.isFinite) return 'max is not finite';
    if (!spec.step.isFinite) return 'step is not finite';
    if (!spec.minSpacing.isFinite) return 'minSpacing is not finite';
    if (spec.min >= spec.max) {
      return spec.min == spec.max ? 'min equals max' : 'min is greater than max';
    }
    if (spec.step <= 0) return 'step must be positive';
    if (spec.minSpacing < 0) return 'minSpacing must not be negative';
    if (spec.trackPx <= 0) return 'trackPx must be positive';
    return null;
  }

  /// Notes attached to every successful result of this solver.
  List<String> get notes {
    final result = <String>[];
    final reason = invalidReason;
    if (reason != null) {
      result.add('invalid spec: $reason');
      return List<String>.unmodifiable(result);
    }
    if (spec.logarithmic && spec.min <= 0) {
      result.add('logarithmic scale disabled: min <= 0; linear mapping used');
    }
    if (!spec.spacingEnforced) {
      result.add(
          'minSpacing exceeds span: spacing clamp disabled, coincidence '
          'allowed but crossing still prevented');
    }
    return List<String>.unmodifiable(result);
  }

  // ---------- domain conversion (pitfall 4) ----------

  double valueToFraction(double value) {
    if (invalidReason != null || !value.isFinite) return 0.0;
    final v = _clampD(value, spec.min, spec.max);
    if (spec.logActive) {
      final lMin = math.log(spec.min);
      final lMax = math.log(spec.max);
      final denominator = lMax - lMin;
      if (denominator <= 0 || !denominator.isFinite) return 0.0;
      return _clampD((math.log(v) - lMin) / denominator, 0.0, 1.0);
    }
    return _clampD((v - spec.min) / spec.span, 0.0, 1.0);
  }

  double fractionToValue(double fraction) {
    final reason = invalidReason;
    if (reason != null) return spec.min.isFinite ? spec.min : 0.0;
    if (!fraction.isFinite) return spec.min;
    final f = _clampD(fraction, 0.0, 1.0);
    if (spec.logActive) {
      final lMin = math.log(spec.min);
      final lMax = math.log(spec.max);
      return _clampD(math.exp(lMin + f * (lMax - lMin)), spec.min, spec.max);
    }
    return _clampD(spec.min + f * spec.span, spec.min, spec.max);
  }

  double valueToPixel(double value) {
    return valueToFraction(value) * spec.trackPx.toDouble();
  }

  /// px -> ratio -> raw value -> nearest snap candidate (pitfall 8).
  double pixelToValue(double pixelX) {
    final reason = invalidReason;
    if (reason != null) return spec.min.isFinite ? spec.min : 0.0;
    if (!pixelX.isFinite) return pixelX > 0 ? spec.max : spec.min;
    final px = _clampD(pixelX, 0.0, spec.trackPx.toDouble());
    return snap(fractionToValue(px / spec.trackPx.toDouble()));
  }

  // ---------- snapping (pitfalls 3 and 5) ----------

  /// Candidate pool = {min, max} union {min + k * step}, generated locally so
  /// endpoints stay reachable even when they are not multiples of step.
  List<double> _candidatePool(double raw) {
    final step = spec.step;
    final ratio = spec.span / step;
    final kMax = ratio.isFinite ? ratio.floorToDouble() : 1.0e12;
    var center = (raw - spec.min) / step;
    if (!center.isFinite) center = 0.0;
    var k = center.roundToDouble();
    if (k < 0) k = 0;
    if (k > kMax) k = kMax;
    if (k > 1.0e12) k = 1.0e12;

    final pool = <double>[spec.min, spec.max];
    for (var offset = -2; offset <= 2; offset++) {
      var candidateK = k + offset;
      if (candidateK < 0) candidateK = 0;
      if (candidateK > kMax) candidateK = kMax;
      if (candidateK > 1.0e12) candidateK = 1.0e12;
      pool.add(_clampD(spec.min + candidateK * step, spec.min, spec.max));
    }
    return pool;
  }

  /// Nearest candidate; ties always go to the smaller value.
  double snap(double raw) {
    final reason = invalidReason;
    if (reason != null) return spec.min.isFinite ? spec.min : 0.0;
    if (!raw.isFinite) return raw > 0 ? spec.max : spec.min;
    final value = _clampD(raw, spec.min, spec.max);
    final pool = _candidatePool(value);
    var best = pool.first;
    var bestDistance = (best - value).abs();
    for (var i = 1; i < pool.length; i++) {
      final candidate = pool[i];
      final distance = (candidate - value).abs();
      if (distance < bestDistance ||
          (distance == bestDistance && candidate < best)) {
        best = candidate;
        bestDistance = distance;
      }
    }
    return best;
  }

  /// Largest candidate that is still <= [raw] (safe side for the low thumb).
  double _snapFloor(double raw) {
    final value = _clampD(raw, spec.min, spec.max);
    var best = spec.min;
    for (final candidate in _candidatePool(value)) {
      if (candidate <= value && candidate > best) best = candidate;
    }
    return best;
  }

  /// Smallest candidate that is still >= [raw] (safe side for the high thumb).
  double _snapCeil(double raw) {
    final value = _clampD(raw, spec.min, spec.max);
    var best = spec.max;
    for (final candidate in _candidatePool(value)) {
      if (candidate >= value && candidate < best) best = candidate;
    }
    return best;
  }

  // ---------- hit testing (pitfall 6) ----------

  Thumb pickThumb(RangeState state, double pixelX) {
    if (invalidReason != null ||
        !pixelX.isFinite ||
        !state.low.isFinite ||
        !state.high.isFinite) {
      return Thumb.low;
    }
    final lowDistance = (pixelX - valueToPixel(state.low)).abs();
    final highDistance = (pixelX - valueToPixel(state.high)).abs();
    return lowDistance <= highDistance ? Thumb.low : Thumb.high;
  }

  // ---------- main drag chain (pitfalls 1, 2, 3) ----------

  RangeResult drag(RangeState state, Thumb thumb, double pixelX) {
    final trace = <String>[];
    final reason = invalidReason;
    if (reason != null) {
      trace.add('invalid spec: $reason; original state returned');
      return _finish(state, false, false, false, trace);
    }
    if (!state.low.isFinite || !state.high.isFinite) {
      trace.add('invalid state: low/high must be finite; original state returned');
      return _finish(state, false, false, false, trace);
    }
    if (!pixelX.isFinite) {
      trace.add('invalid pixelX: must be finite; original state returned');
      return _finish(state, false, false, false, trace);
    }
    trace.addAll(notes);

    var initialLow = _clampD(state.low, spec.min, spec.max);
    var initialHigh = _clampD(state.high, spec.min, spec.max);
    if (initialLow > initialHigh) {
      final swap = initialLow;
      initialLow = initialHigh;
      initialHigh = swap;
      trace.add('input state low > high; normalized by ordering');
    }
    if (initialLow != state.low || initialHigh != state.high) {
      trace.add('input state values outside [min,max]; clamped into range');
    }

    final px = _clampD(pixelX, 0.0, spec.trackPx.toDouble());
    if (px != pixelX) trace.add('pixelX clamped to track [0, ${spec.trackPx}]');

    // pixel -> raw domain value
    final raw = fractionToValue(px / spec.trackPx.toDouble());

    // clamp to [min,max]
    var value = _clampD(raw, spec.min, spec.max);
    var clamped = value != raw;
    if (clamped) trace.add('raw value clamped to [min,max]');

    // first snap
    var snappedValue = snap(value);
    var snapped = snappedValue != value;
    if (snapped) trace.add('value snapped to nearest step candidate');
    value = snappedValue;

    // crossing detection AFTER clamp + snap (pitfall 1)
    var swapped = false;
    var draggedRole = thumb;
    var low = initialLow;
    var high = initialHigh;
    final other = thumb == Thumb.low ? initialHigh : initialLow;
    if ((thumb == Thumb.low && value > other) ||
        (thumb == Thumb.high && value < other)) {
      swapped = true;
      draggedRole = thumb == Thumb.low ? Thumb.high : Thumb.low;
      if (thumb == Thumb.low) {
        low = initialHigh;
      } else {
        high = initialLow;
      }
      trace.add('crossed the other thumb after clamp+snap: thumbs swapped '
          'identities, other thumb value preserved');
    }

    if (spec.spacingEnforced) {
      if (draggedRole == Thumb.low) {
        final limit = _clampD(high - spec.minSpacing, spec.min, spec.max);
        if (value > limit) {
          value = limit;
          clamped = true;
          trace.add('low clamped to high - minSpacing; other thumb unchanged');
        }
        final reSnapped = _snapFloor(value);
        if (reSnapped != value) {
          value = reSnapped;
          snapped = true;
          trace.add('low re-snapped downward after spacing clamp');
        }
        low = value;
      } else {
        final limit = _clampD(low + spec.minSpacing, spec.min, spec.max);
        if (value < limit) {
          value = limit;
          clamped = true;
          trace.add('high clamped to low + minSpacing; other thumb unchanged');
        }
        final reSnapped = _snapCeil(value);
        if (reSnapped != value) {
          value = reSnapped;
          snapped = true;
          trace.add('high re-snapped upward after spacing clamp');
        }
        high = value;
      }
    } else {
      if (draggedRole == Thumb.low) {
        low = value;
      } else {
        high = value;
      }
    }

    return _finish(RangeState(low: low, high: high), swapped, clamped, snapped,
        trace);
  }

  // ---------- keyboard / accessibility (pitfall 7) ----------

  RangeResult step(RangeState state, Thumb thumb, int deltaSteps) {
    final reason = invalidReason;
    if (reason != null) {
      return _finish(state, false, false, false, <String>[
        'invalid spec: $reason; original state returned',
      ]);
    }
    if (!state.low.isFinite || !state.high.isFinite) {
      return _finish(state, false, false, false, <String>[
        'invalid state: low/high must be finite; original state returned',
      ]);
    }
    final current = thumb == Thumb.low ? state.low : state.high;
    final target = current + deltaSteps.toDouble() * spec.step;
    return drag(state, thumb, valueToPixel(target));
  }

  RangeResult _finish(RangeState state, bool swapped, bool clamped, bool snapped,
      List<String> trace) {
    return RangeResult(
      state: state,
      swapped: swapped,
      clamped: clamped,
      snapped: snapped,
      notes: trace,
    );
  }
}

/// Functional wrappers for callers that prefer top-level functions.
double snapToSpec(RangeSpec spec, double raw) =>
    RangeSliderSolver(spec).snap(raw);

RangeResult dragRange(
        RangeSpec spec, RangeState state, Thumb thumb, double pixelX) =>
    RangeSliderSolver(spec).drag(state, thumb, pixelX);

RangeResult stepRange(
        RangeSpec spec, RangeState state, Thumb thumb, int deltaSteps) =>
    RangeSliderSolver(spec).step(state, thumb, deltaSteps);

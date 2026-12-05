// file: lib/core/speech/speech_queue.dart
//
// Sentence-level speech queue: splitting, stable chunk ids, ratio checkpoints,
// three-tier priority with suspend/resume, speed-scaled estimates and progress
// reconciliation. Pure Dart: no Flutter, no dart:io, no DateTime, no Timer.
// Every millisecond value is passed in / handed out as an int.

/// Default upper bound (in UTF-16 units) for a single chunk.
const int kDefaultMaxChunkChars = 120;

/// Default narration cost per UTF-16 unit at speed 1.0.
const int kDefaultMsPerUnit = 130;

/// Default playback speed.
const double kDefaultSpeed = 1.0;

/// Lowest accepted playback speed.
const double kMinSpeed = 0.5;

/// Highest accepted playback speed.
const double kMaxSpeed = 4.0;

/// The eight abbreviations that never terminate a sentence.
const List<String> kDefaultAbbreviations = <String>[
  'Mr.',
  'Mrs.',
  'Dr.',
  'Ms.',
  'Prof.',
  'St.',
  'vs.',
  'e.g.',
];

/// Three priority tiers: `system` > `user` > `normal`.
enum SpeechPriority { normal, user, system }

const int _kDot = 0x2E;
const int _kComma = 0x2C;
const int _kCjkComma = 0xFF0C;
const int _kSemicolon = 0x3B;
const int _kCjkSemicolon = 0xFF1B;
const int _kEnumerationComma = 0x3001;
const int _kSpace = 0x20;
const int _kTab = 0x09;
const int _kNoBreakSpace = 0xA0;
const int _kIdeographicSpace = 0x3000;
const int _kFullStop = 0x3002;
const int _kFullExclamation = 0xFF01;
const int _kFullQuestion = 0xFF1F;
const int _kExclamation = 0x21;
const int _kQuestion = 0x3F;
const int _kEllipsis = 0x2026;
const int _kRightDoubleQuote = 0x201D;
const int _kRightSingleQuote = 0x2019;

double _clampDouble(double value, double low, double high) {
  if (value.isNaN) {
    return low;
  }
  if (value < low) {
    return low;
  }
  if (value > high) {
    return high;
  }
  return value;
}

/// Sanitizes a speed without touching any counter; used by value objects.
double _sanitizeSpeedPure(double value) {
  if (value.isNaN || value.isInfinite || value <= 0) {
    return kDefaultSpeed;
  }
  return _clampDouble(value, kMinSpeed, kMaxSpeed);
}

bool _isSpace(int code) {
  return code == _kSpace ||
      code == _kTab ||
      code == 0x0A ||
      code == 0x0D ||
      code == _kNoBreakSpace ||
      code == _kIdeographicSpace;
}

bool _isEndPunctuation(int code) {
  return code == _kFullStop ||
      code == _kFullExclamation ||
      code == _kFullQuestion ||
      code == _kExclamation ||
      code == _kQuestion ||
      code == _kEllipsis ||
      code == _kDot;
}

bool _isClosingMark(int code) {
  return code == 0x22 || // "
      code == 0x27 || // '
      code == _kRightDoubleQuote || // ”
      code == _kRightSingleQuote || // ’
      code == 0xFF09 || // ）
      code == 0x29 || // )
      code == 0x300D || // 」
      code == 0x300F || // 』
      code == 0x300B || // 》
      code == 0x3011; // 】
}

bool _isSoftBreak(int code) {
  return code == _kComma ||
      code == _kCjkComma ||
      code == _kSemicolon ||
      code == _kCjkSemicolon ||
      code == _kEnumerationComma ||
      code == _kSpace ||
      code == _kTab ||
      code == _kIdeographicSpace ||
      code == _kNoBreakSpace;
}

bool _isHighSurrogate(int code) {
  return code >= 0xD800 && code <= 0xDBFF;
}

bool _isLowSurrogate(int code) {
  return code >= 0xDC00 && code <= 0xDFFF;
}

/// One speakable unit of text, produced only by [SpeechQueue].
class SpeechChunk {
  const SpeechChunk({
    required this.id,
    required this.paragraphIndex,
    required this.sentenceIndex,
    required this.text,
    this.hardCut = false,
  });

  /// Structural id: `"<paragraphIndex>:<sentenceIndex>"`. No content hash.
  final String id;

  /// Zero-based paragraph (line) index the chunk came from.
  final int paragraphIndex;

  /// Zero-based position of the chunk inside its paragraph.
  final int sentenceIndex;

  /// The exact text handed to the engine.
  final String text;

  /// True when the splitter had to cut at the hard limit.
  final bool hardCut;

  /// Length in UTF-16 units, which is what the engine counts.
  int get units => text.length;

  /// `ceil(units * msPerUnit / speed)`, with a sanitized speed.
  int estimateMs({
    int msPerUnit = kDefaultMsPerUnit,
    double speed = kDefaultSpeed,
  }) {
    final int perUnit = msPerUnit < 0 ? 0 : msPerUnit;
    final double safeSpeed = _sanitizeSpeedPure(speed);
    final double raw = units * perUnit / safeSpeed;
    if (raw <= 0) {
      return 0;
    }
    return raw.ceil();
  }

  Map<String, Object?> toJson() {
    return <String, Object?>{
      'id': id,
      'paragraph': paragraphIndex,
      'sentence': sentenceIndex,
      'units': units,
      'hardCut': hardCut,
    };
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) {
      return true;
    }
    return other is SpeechChunk &&
        other.id == id &&
        other.paragraphIndex == paragraphIndex &&
        other.sentenceIndex == sentenceIndex &&
        other.text == text &&
        other.hardCut == hardCut;
  }

  @override
  int get hashCode => Object.hash(id, paragraphIndex, sentenceIndex, text, hardCut);

  @override
  String toString() => 'SpeechChunk($id, "$text", hardCut: $hardCut)';
}

/// One queued speech request: a whole text (possibly several paragraphs).
class SpeechTask {
  SpeechTask({
    required this.id,
    required this.priority,
    required this.sequence,
    required List<SpeechChunk> chunks,
    required this.paragraphCount,
  }) : chunks = List<SpeechChunk>.unmodifiable(chunks);

  final String id;
  final SpeechPriority priority;
  final int sequence;
  final List<SpeechChunk> chunks;
  final int paragraphCount;

  int get units {
    int total = 0;
    for (final SpeechChunk chunk in chunks) {
      total += chunk.units;
    }
    return total;
  }

  bool get isEmpty => chunks.isEmpty;

  SpeechTask copyWith({List<SpeechChunk>? chunks, int? paragraphCount}) {
    return SpeechTask(
      id: id,
      priority: priority,
      sequence: sequence,
      chunks: chunks ?? this.chunks,
      paragraphCount: paragraphCount ?? this.paragraphCount,
    );
  }

  @override
  String toString() =>
      'SpeechTask($id, ${priority.name}, ${chunks.length} chunks, $units units)';
}

/// A resumable position: chunk id plus ratio inside that chunk.
class SpeechCheckpoint {
  const SpeechCheckpoint({
    required this.taskId,
    required this.chunkId,
    required this.paragraphIndex,
    required this.ratio,
    required this.fallback,
  });

  final String taskId;
  final String chunkId;
  final int paragraphIndex;

  /// Spoken units of the chunk divided by the chunk length, in `[0, 1]`.
  final double ratio;

  /// True when the anchored chunk id disappeared and a paragraph head was used.
  final bool fallback;

  Map<String, Object?> toJson() {
    return <String, Object?>{
      'task': taskId,
      'chunk': chunkId,
      'paragraph': paragraphIndex,
      'ratio': ratio,
      'fallback': fallback,
    };
  }

  @override
  String toString() =>
      'SpeechCheckpoint($taskId/$chunkId @ ${ratio.toStringAsFixed(2)})';
}

/// One entry of a [SpeechPlan].
class SpeechPlanItem {
  const SpeechPlanItem({
    required this.taskId,
    required this.chunk,
    required this.estimateMs,
    required this.ratio,
  });

  final String taskId;
  final SpeechChunk chunk;
  final int estimateMs;
  final double ratio;

  @override
  String toString() => 'SpeechPlanItem($taskId/${chunk.id}, ${estimateMs}ms)';
}

/// Immutable snapshot of what will be spoken next, in playback order.
class SpeechPlan {
  SpeechPlan({
    required this.current,
    required List<SpeechPlanItem> upcoming,
    required this.totalEstimateMs,
  }) : upcoming = List<SpeechPlanItem>.unmodifiable(upcoming);

  final SpeechPlanItem? current;
  final List<SpeechPlanItem> upcoming;

  /// Sum of the remaining estimate of [current] plus every upcoming item.
  final int totalEstimateMs;

  int get chunkCount => upcoming.length + (current == null ? 0 : 1);

  bool get isEmpty => current == null && upcoming.isEmpty;

  @override
  String toString() =>
      'SpeechPlan($chunkCount chunks, $totalEstimateMs ms)';
}

class _Piece {
  const _Piece(this.text, this.hardCut);

  final String text;
  final bool hardCut;
}

class _TaskState {
  _TaskState(this.task);

  SpeechTask task;
  int doneUnits = 0;
}

class _Frame {
  _Frame(this.state, this.chunkIndex, this.ratio);

  final _TaskState state;
  int chunkIndex;
  double ratio;

  SpeechTask get task => state.task;

  SpeechChunk? get chunk {
    if (chunkIndex < 0 || chunkIndex >= task.chunks.length) {
      return null;
    }
    return task.chunks[chunkIndex];
  }
}

/// The scheduler itself. All scheduling state changes bump [generation].
class SpeechQueue {
  SpeechQueue({
    int maxChunkChars = kDefaultMaxChunkChars,
    int msPerUnit = kDefaultMsPerUnit,
    double speed = kDefaultSpeed,
    List<String> abbreviations = kDefaultAbbreviations,
  })  : _maxChunkChars = maxChunkChars < 1 ? 1 : maxChunkChars,
        _msPerUnit = msPerUnit < 0 ? 0 : msPerUnit,
        _abbreviations = List<String>.unmodifiable(abbreviations) {
    _speed = _sanitizeSpeed(speed);
  }

  final int _maxChunkChars;
  final int _msPerUnit;
  final List<String> _abbreviations;

  late double _speed;

  final List<_TaskState> _pending = <_TaskState>[];
  final List<_Frame> _suspended = <_Frame>[];
  final List<_TaskState> _archive = <_TaskState>[];
  _Frame? _playing;

  int _generation = 0;
  int _staleResults = 0;
  int _badInputs = 0;
  int _interruptedCount = 0;
  int _mergedAdjacent = 0;
  int _splitFallback = 0;
  bool _resumeFallback = false;
  int _sequence = 0;

  // ---------------------------------------------------------------- config --

  int get maxChunkChars => _maxChunkChars;
  int get msPerUnit => _msPerUnit;
  double get speed => _speed;

  // -------------------------------------------------------------- counters --

  /// Increments on every scheduling state change.
  int get generation => _generation;

  /// Callbacks rejected because they carried an outdated generation.
  int get staleResults => _staleResults;

  /// Degraded numeric inputs (NaN / Infinity / non-positive speed).
  int get badInputs => _badInputs;

  /// Chunks dropped by [interrupt].
  int get interruptedCount => _interruptedCount;

  /// Adjacent duplicates collapsed inside one paragraph.
  int get mergedAdjacent => _mergedAdjacent;

  /// Surrogate pairs dropped because a hard cut would have split them.
  int get splitFallback => _splitFallback;

  /// True when the last [replanCurrent] could not find the old chunk id.
  bool get resumeFallback => _resumeFallback;

  // ---------------------------------------------------------------- state ---

  bool get isPlaying {
    final _Frame? frame = _playing;
    return frame != null && frame.chunk != null;
  }

  /// Empty queue or a queue holding only empty texts.
  bool get canPlay => isPlaying;

  String? get currentTaskId {
    final _Frame? frame = _playing;
    return frame?.task.id;
  }

  SpeechChunk? get currentChunk {
    final _Frame? frame = _playing;
    return frame?.chunk;
  }

  List<SpeechChunk> get currentChunks {
    final _Frame? frame = _playing;
    if (frame == null) {
      return const <SpeechChunk>[];
    }
    return frame.task.chunks;
  }

  int get chunkIndex {
    final _Frame? frame = _playing;
    if (frame == null) {
      return -1;
    }
    return frame.chunkIndex;
  }

  double get currentRatio {
    final _Frame? frame = _playing;
    if (frame == null) {
      return 0.0;
    }
    return frame.ratio;
  }

  /// Every live task (playing, pending, suspended) ordered by enqueue time.
  List<SpeechTask> get tasks {
    final List<SpeechTask> all = <SpeechTask>[];
    final _Frame? frame = _playing;
    if (frame != null) {
      all.add(frame.task);
    }
    for (final _TaskState state in _pending) {
      all.add(state.task);
    }
    for (final _Frame suspendedFrame in _suspended) {
      all.add(suspendedFrame.task);
    }
    for (final _TaskState state in _archive) {
      all.add(state.task);
    }
    all.sort((SpeechTask a, SpeechTask b) => a.sequence.compareTo(b.sequence));
    return List<SpeechTask>.unmodifiable(all);
  }

  SpeechTask? taskById(String id) {
    for (final SpeechTask task in tasks) {
      if (task.id == id) {
        return task;
      }
    }
    return null;
  }

  List<String> get pendingTaskIds => List<String>.unmodifiable(
        _pending.map((_TaskState state) => state.task.id),
      );

  List<String> get suspendedTaskIds => List<String>.unmodifiable(
        _suspended.map((_Frame frame) => frame.task.id),
      );

  /// True when the current chunk is the last chunk of the current document.
  bool get atEnd {
    final _Frame? frame = _playing;
    if (frame == null) {
      return true;
    }
    return frame.chunkIndex >= frame.task.chunks.length - 1;
  }

  /// True when the current chunk is the first chunk of the current document.
  bool get atStart {
    final _Frame? frame = _playing;
    if (frame == null) {
      return true;
    }
    return frame.chunkIndex <= 0;
  }

  int get totalUnits {
    int total = 0;
    final _Frame? frame = _playing;
    if (frame != null) {
      total += frame.task.units;
    }
    for (final _TaskState state in _pending) {
      total += state.task.units;
    }
    for (final _Frame suspendedFrame in _suspended) {
      total += suspendedFrame.task.units;
    }
    for (final _TaskState state in _archive) {
      total += state.task.units;
    }
    return total;
  }

  int get _completedRaw {
    int done = 0;
    final _Frame? frame = _playing;
    if (frame != null) {
      done += frame.state.doneUnits;
      final SpeechChunk? chunk = frame.chunk;
      if (chunk != null) {
        done += (chunk.units * frame.ratio).round();
      }
    }
    for (final _TaskState state in _pending) {
      done += state.doneUnits;
    }
    for (final _Frame suspendedFrame in _suspended) {
      done += suspendedFrame.state.doneUnits;
    }
    for (final _TaskState state in _archive) {
      done += state.doneUnits;
    }
    return done;
  }

  int get completedUnits {
    final int total = totalUnits;
    final int done = _completedRaw;
    if (done < 0) {
      return 0;
    }
    return done > total ? total : done;
  }

  /// Always exactly `totalUnits - completedUnits`, so the identity holds.
  int get remainingUnits => totalUnits - completedUnits;

  double get progress {
    final int total = totalUnits;
    if (total == 0) {
      return 0.0;
    }
    return completedUnits / total;
  }

  SpeechCheckpoint? get checkpoint {
    final _Frame? frame = _playing;
    if (frame == null) {
      return null;
    }
    final SpeechChunk? chunk = frame.chunk;
    if (chunk == null) {
      return null;
    }
    return SpeechCheckpoint(
      taskId: frame.task.id,
      chunkId: chunk.id,
      paragraphIndex: chunk.paragraphIndex,
      ratio: frame.ratio,
      fallback: _resumeFallback,
    );
  }

  // -------------------------------------------------------------- mutations --

  /// Queues [text] and returns the task id. Never throws.
  String enqueue(
    String text, {
    SpeechPriority priority = SpeechPriority.normal,
    String? id,
  }) {
    _generation += 1;
    _resumeFallback = false;
    final String taskId = _uniqueId(id ?? 'task-${_sequence + 1}');
    final SpeechTask task = SpeechTask(
      id: taskId,
      priority: priority,
      sequence: _sequence,
      chunks: _buildChunks(text),
      paragraphCount: _countParagraphs(text),
    );
    _sequence += 1;
    final _TaskState state = _TaskState(task);
    if (priority == SpeechPriority.normal) {
      _pending.add(state);
    } else {
      // Interjections go before every equal-or-lower tier, so `system` always
      // outranks `user` while keeping FIFO inside a tier.
      int at = 0;
      while (at < _pending.length &&
          _pending[at].task.priority.index >= priority.index) {
        at += 1;
      }
      _pending.insert(at, state);
    }
    if (_playing == null) {
      _startNext();
    }
    return taskId;
  }

  /// Speed change; every unplayed `estimateMs` is recomputed on the next read.
  void setSpeed(double value) {
    _generation += 1;
    _speed = _sanitizeSpeed(value);
  }

  /// Engine callback: the current chunk is fully spoken.
  bool advance() {
    _generation += 1;
    final _Frame? frame = _playing;
    if (frame == null) {
      _startNext();
      return isPlaying;
    }
    final SpeechChunk? chunk = frame.chunk;
    if (chunk != null) {
      frame.state.doneUnits += chunk.units;
    }
    frame.ratio = 0.0;

    final _TaskState? preemptor = _preemptiveHead();
    if (preemptor != null &&
        preemptor.task.priority.index > frame.task.priority.index) {
      final int nextIndex = frame.chunkIndex + 1;
      if (nextIndex < frame.task.chunks.length) {
        _suspended.add(_Frame(frame.state, nextIndex, 0.0));
      }
      _playing = null;
      _startNext();
      return isPlaying;
    }

    final int nextIndex = frame.chunkIndex + 1;
    if (nextIndex < frame.task.chunks.length) {
      frame.chunkIndex = nextIndex;
      frame.ratio = 0.0;
      return true;
    }
    _archive.add(frame.state);
    _playing = null;
    _startNext();
    return isPlaying;
  }

  /// Drops the current chunk, clears the suspend stack, jumps to a task head.
  ///
  /// A task id that is not known anywhere is a quiet no-op: nothing is dropped,
  /// nothing is counted. The target may be the playing task, a queued task or a
  /// suspended one; in every case playback restarts at a chunk head, ratio 0.
  void interrupt({String? taskId, int chunkIndex = 0}) {
    _generation += 1;
    _resumeFallback = false;
    final _Frame? frame = _playing;
    final int target = chunkIndex < 0 ? 0 : chunkIndex;

    _Frame? targetFrame;
    _Frame? suspendedTarget;
    int pendingIndex = -1;

    if (taskId == null) {
      targetFrame = frame;
    } else {
      if (frame != null && frame.task.id == taskId) {
        targetFrame = frame;
      }
      if (targetFrame == null) {
        for (int i = 0; i < _pending.length; i++) {
          if (_pending[i].task.id == taskId) {
            pendingIndex = i;
            break;
          }
        }
      }
      if (targetFrame == null && pendingIndex < 0) {
        for (int i = 0; i < _suspended.length; i++) {
          if (_suspended[i].task.id == taskId) {
            suspendedTarget = _suspended[i];
            break;
          }
        }
      }
      if (targetFrame == null && pendingIndex < 0 && suspendedTarget == null) {
        return;
      }
    }

    if (frame != null && frame.chunk != null) {
      _interruptedCount += 1;
    }
    _suspended.clear();

    _Frame? next;
    if (pendingIndex >= 0) {
      final _TaskState state = _pending.removeAt(pendingIndex);
      next = _Frame(state, 0, 0.0);
    } else if (suspendedTarget != null) {
      next = suspendedTarget;
    } else {
      next = targetFrame;
    }

    if (next == null) {
      _playing = null;
      _startNext();
      return;
    }
    next.state.doneUnits = 0;
    next.chunkIndex = target < next.task.chunks.length ? target : 0;
    next.ratio = 0.0;
    _playing = next;
  }

  /// Engine callback for intra-chunk progress (audio position).
  void seek(double ratio) {
    _generation += 1;
    final _Frame? frame = _playing;
    if (frame == null || frame.chunk == null) {
      return;
    }
    frame.ratio = _sanitizeRatio(ratio);
  }

  /// Re-splits the current document (font size / splitting change) and
  /// re-anchors the checkpoint on `chunkId`, falling back to the same
  /// paragraph head when the id no longer exists.
  void replanCurrent(String text) {
    _generation += 1;
    _resumeFallback = false;
    final _Frame? frame = _playing;
    if (frame == null) {
      return;
    }
    final SpeechChunk? previous = frame.chunk;
    final String? previousId = previous?.id;
    final int previousParagraph = previous?.paragraphIndex ?? 0;
    final double previousRatio = frame.ratio;

    final List<SpeechChunk> chunks = _buildChunks(text);
    frame.state.task = frame.state.task.copyWith(
      chunks: chunks,
      paragraphCount: _countParagraphs(text),
    );

    int anchored = -1;
    if (previousId != null) {
      for (int i = 0; i < chunks.length; i++) {
        if (chunks[i].id == previousId) {
          anchored = i;
          break;
        }
      }
    }
    if (anchored >= 0) {
      frame.chunkIndex = anchored;
      frame.ratio = previousRatio;
    } else {
      int fallback = -1;
      for (int i = 0; i < chunks.length; i++) {
        if (chunks[i].paragraphIndex == previousParagraph) {
          fallback = i;
          break;
        }
      }
      if (fallback < 0 && chunks.isNotEmpty) {
        fallback = 0;
      }
      if (fallback < 0) {
        _playing = null;
        _startNext();
        return;
      }
      frame.chunkIndex = fallback;
      frame.ratio = 0.0;
      _resumeFallback = true;
    }
    int done = 0;
    for (int i = 0; i < frame.chunkIndex && i < chunks.length; i++) {
      done += chunks[i].units;
    }
    frame.state.doneUnits = done;
  }

  /// Accepts an async result only when it belongs to the live generation.
  bool acceptCallback(int generation) {
    if (generation != _generation) {
      _staleResults += 1;
      return false;
    }
    return true;
  }

  // ----------------------------------------------------------- pure queries --

  /// Next chunk of the current document; `null` at the document end.
  SpeechChunk? next() {
    final _Frame? frame = _playing;
    if (frame == null) {
      return null;
    }
    final int index = frame.chunkIndex + 1;
    if (index < 0 || index >= frame.task.chunks.length) {
      return null;
    }
    return frame.task.chunks[index];
  }

  /// Previous chunk of the current document; `null` at the document start.
  SpeechChunk? previous() {
    final _Frame? frame = _playing;
    if (frame == null) {
      return null;
    }
    final int index = frame.chunkIndex - 1;
    if (index < 0 || index >= frame.task.chunks.length) {
      return null;
    }
    return frame.task.chunks[index];
  }

  /// Playback order snapshot; nothing is mutated.
  SpeechPlan plan() {
    SpeechPlanItem? current;
    final List<SpeechPlanItem> upcoming = <SpeechPlanItem>[];
    int total = 0;

    final _Frame? frame = _playing;
    if (frame != null) {
      final SpeechChunk? chunk = frame.chunk;
      if (chunk != null) {
        final int spoken = (chunk.units * frame.ratio).round();
        int left = chunk.units - spoken;
        if (left < 0) {
          left = 0;
        }
        final int ms = _estimate(left);
        current = SpeechPlanItem(
          taskId: frame.task.id,
          chunk: chunk,
          estimateMs: ms,
          ratio: frame.ratio,
        );
        total += ms;
      }
      for (int i = frame.chunkIndex + 1; i < frame.task.chunks.length; i++) {
        final SpeechChunk chunk = frame.task.chunks[i];
        final int ms = _estimate(chunk.units);
        upcoming.add(SpeechPlanItem(
          taskId: frame.task.id,
          chunk: chunk,
          estimateMs: ms,
          ratio: 0.0,
        ));
        total += ms;
      }
    }

    for (final _TaskState state in _orderedPending()) {
      for (final SpeechChunk chunk in state.task.chunks) {
        final int ms = _estimate(chunk.units);
        upcoming.add(SpeechPlanItem(
          taskId: state.task.id,
          chunk: chunk,
          estimateMs: ms,
          ratio: 0.0,
        ));
        total += ms;
      }
    }

    for (int i = _suspended.length - 1; i >= 0; i--) {
      final _Frame suspendedFrame = _suspended[i];
      for (int k = suspendedFrame.chunkIndex;
          k < suspendedFrame.task.chunks.length;
          k++) {
        final SpeechChunk chunk = suspendedFrame.task.chunks[k];
        final int ms = _estimate(chunk.units);
        upcoming.add(SpeechPlanItem(
          taskId: suspendedFrame.task.id,
          chunk: chunk,
          estimateMs: ms,
          ratio: 0.0,
        ));
        total += ms;
      }
    }

    return SpeechPlan(
      current: current,
      upcoming: upcoming,
      totalEstimateMs: total,
    );
  }

  // ---------------------------------------------------------------- private --

  double _sanitizeSpeed(double value) {
    if (value.isNaN || value.isInfinite || value <= 0) {
      _badInputs += 1;
      return kDefaultSpeed;
    }
    return _clampDouble(value, kMinSpeed, kMaxSpeed);
  }

  double _sanitizeRatio(double value) {
    if (value.isNaN || value.isInfinite) {
      _badInputs += 1;
      return 0.0;
    }
    return _clampDouble(value, 0.0, 1.0);
  }

  int _estimate(int units) {
    if (units <= 0) {
      return 0;
    }
    final double raw = units * _msPerUnit / _speed;
    return raw.ceil();
  }

  _TaskState? _preemptiveHead() {
    for (final _TaskState state in _pending) {
      if (state.task.priority != SpeechPriority.normal) {
        return state;
      }
    }
    return null;
  }

  List<_TaskState> _orderedPending() {
    final List<_TaskState> ordered = <_TaskState>[];
    for (final _TaskState state in _pending) {
      if (state.task.priority != SpeechPriority.normal) {
        ordered.add(state);
      }
    }
    for (final _TaskState state in _pending) {
      if (state.task.priority == SpeechPriority.normal) {
        ordered.add(state);
      }
    }
    return ordered;
  }

  void _startNext() {
    while (true) {
      int pick = -1;
      for (int i = 0; i < _pending.length; i++) {
        if (_pending[i].task.priority != SpeechPriority.normal) {
          pick = i;
          break;
        }
      }
      if (pick >= 0) {
        final _TaskState state = _pending.removeAt(pick);
        if (state.task.chunks.isEmpty) {
          _archive.add(state);
          continue;
        }
        _playing = _Frame(state, 0, 0.0);
        return;
      }
      if (_suspended.isNotEmpty) {
        final _Frame frame = _suspended.removeLast();
        if (frame.chunk == null) {
          continue;
        }
        _playing = frame;
        return;
      }
      if (_pending.isNotEmpty) {
        final _TaskState state = _pending.removeAt(0);
        if (state.task.chunks.isEmpty) {
          _archive.add(state);
          continue;
        }
        _playing = _Frame(state, 0, 0.0);
        return;
      }
      _playing = null;
      return;
    }
  }

  bool _hasTaskId(String id) {
    final _Frame? frame = _playing;
    if (frame != null && frame.task.id == id) {
      return true;
    }
    for (final _TaskState state in _pending) {
      if (state.task.id == id) {
        return true;
      }
    }
    for (final _Frame suspendedFrame in _suspended) {
      if (suspendedFrame.task.id == id) {
        return true;
      }
    }
    return false;
  }

  String _uniqueId(String base) {
    if (!_hasTaskId(base)) {
      return base;
    }
    int suffix = 2;
    String candidate = '$base-$suffix';
    while (_hasTaskId(candidate)) {
      suffix += 1;
      candidate = '$base-$suffix';
    }
    return candidate;
  }

  int _countParagraphs(String text) {
    if (text.isEmpty) {
      return 0;
    }
    return text.split('\n').length;
  }

  List<SpeechChunk> _buildChunks(String text) {
    final List<SpeechChunk> chunks = <SpeechChunk>[];
    final List<String> paragraphs = text.split('\n');
    for (int p = 0; p < paragraphs.length; p++) {
      final List<String> sentences = _splitSentences(paragraphs[p]);
      final List<_Piece> pieces = <_Piece>[];
      // Dedup runs on whole sentences, before long-cutting, so two identical
      // hard-cut halves of one sentence are never collapsed into one.
      String previousSentence = '';
      bool hasPreviousSentence = false;
      for (final String sentence in sentences) {
        final String trimmedSentence = sentence.trim();
        if (trimmedSentence.isEmpty) {
          continue;
        }
        if (hasPreviousSentence && trimmedSentence == previousSentence) {
          _mergedAdjacent += 1;
          continue;
        }
        previousSentence = trimmedSentence;
        hasPreviousSentence = true;
        pieces.addAll(_cutLong(trimmedSentence));
      }
      int index = 0;
      for (final _Piece piece in pieces) {
        final String trimmedPiece = piece.text.trim();
        if (trimmedPiece.isEmpty) {
          continue;
        }
        chunks.add(SpeechChunk(
          id: '$p:$index',
          paragraphIndex: p,
          sentenceIndex: index,
          text: trimmedPiece,
          hardCut: piece.hardCut,
        ));
        index += 1;
      }
    }
    return chunks;
  }

  List<String> _splitSentences(String paragraph) {
    final List<String> sentences = <String>[];
    final int length = paragraph.length;
    int start = 0;
    int i = 0;
    while (i < length) {
      final int code = paragraph.codeUnitAt(i);
      bool isEnd = false;
      if (_isEndPunctuation(code)) {
        if (code == _kDot) {
          final bool boundary =
              i + 1 >= length || _isSpace(paragraph.codeUnitAt(i + 1));
          if (boundary && !_endsWithAbbreviation(paragraph, i + 1)) {
            isEnd = true;
          }
        } else {
          isEnd = true;
        }
      }
      if (!isEnd) {
        i += 1;
        continue;
      }
      int end = i + 1;
      while (end < length) {
        final int nextCode = paragraph.codeUnitAt(end);
        if (_isEndPunctuation(nextCode) || _isClosingMark(nextCode)) {
          end += 1;
          continue;
        }
        break;
      }
      while (end < length && _isSpace(paragraph.codeUnitAt(end))) {
        end += 1;
      }
      sentences.add(paragraph.substring(start, end));
      start = end;
      i = end;
    }
    if (start < length) {
      final String tail = paragraph.substring(start);
      if (tail.trim().isNotEmpty) {
        sentences.add(tail);
      }
    }
    return sentences;
  }

  bool _endsWithAbbreviation(String text, int end) {
    int tokenStart = end - 1;
    while (tokenStart > 0 && !_isSpace(text.codeUnitAt(tokenStart - 1))) {
      tokenStart -= 1;
    }
    final String token = text.substring(tokenStart, end);
    for (final String abbreviation in _abbreviations) {
      if (abbreviation == token) {
        return true;
      }
    }
    return false;
  }

  List<_Piece> _cutLong(String sentence) {
    final int limit = _maxChunkChars;
    final int length = sentence.length;
    if (length <= limit) {
      return <_Piece>[_Piece(sentence, false)];
    }
    final List<_Piece> pieces = <_Piece>[];
    int start = 0;
    while (start < length) {
      if (length - start <= limit) {
        pieces.add(_Piece(sentence.substring(start), false));
        break;
      }
      final int hardEnd = start + limit;
      int cut = -1;
      for (int i = hardEnd; i > start; i--) {
        if (_isSoftBreak(sentence.codeUnitAt(i - 1))) {
          cut = i;
          break;
        }
      }
      if (cut > start) {
        pieces.add(_Piece(sentence.substring(start, cut), false));
        start = cut;
        continue;
      }
      cut = hardEnd;
      final bool splitsPair = cut < length &&
          _isHighSurrogate(sentence.codeUnitAt(cut - 1)) &&
          _isLowSurrogate(sentence.codeUnitAt(cut));
      if (splitsPair) {
        _splitFallback += 1;
        if (cut - 1 > start) {
          pieces.add(_Piece(sentence.substring(start, cut - 1), true));
          start = cut + 1;
          continue;
        }
        pieces.add(_Piece(sentence.substring(start, cut + 1), true));
        start = cut + 1;
        continue;
      }
      pieces.add(_Piece(sentence.substring(start, cut), true));
      start = cut;
    }
    return pieces;
  }
}

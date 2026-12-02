// file: lib/core/upload/upload_progress.dart

/// 单调进度：只增不减，按**字节**加权（不是片数），失败片不计入已完成。
///
/// 两条不变量：
/// 1. [value] 永不回退——失败、重复上报、乱序上报都不会让它变小；
/// 2. [value] == 1.0 **当且仅当**每一片都成功（总量 <= 0 的退化场景除外，
///    那时按需求固定返回 0.0，而不是 NaN/1.0）。
class UploadProgress {
  final List<int> _sizes;
  final Set<int> _done = <int>{};
  final Set<int> _failed = <int>{};

  UploadProgress({required List<int> chunkSizes})
      : _sizes = List<int>.unmodifiable(chunkSizes);

  /// 片数。
  int get chunkCount => _sizes.length;

  /// 总字节数 = 各片大小之和（<= 0 的片视为 0，不拉低分母）。
  /// 与 `ChunkPlan.totalBytes` 同一份片大小列表时必须相等。
  int get totalBytes => _totalBytes;
  late final int _totalBytes = _sum(_sizes);

  /// 已确认**成功**的字节数；失败片、未完成片里的字节都不算。
  int get doneBytes {
    int sum = 0;
    for (final int index in _done) {
      final int size = _sizes[index];
      if (size > 0) sum += size;
    }
    return sum;
  }

  /// 0..1，只增不减；总量 <= 0 时返回 0.0（不是 NaN，也不是 1.0）。
  double get value {
    final int total = totalBytes;
    if (total <= 0) return 0.0;
    final double raw = doneBytes / total;
    if (raw <= 0.0) return 0.0;
    if (raw >= 1.0) return 1.0;
    return raw;
  }

  /// 距离 100% 还差多少字节，恒 >= 0。
  int get remainingBytes {
    final int rest = totalBytes - doneBytes;
    return rest > 0 ? rest : 0;
  }

  /// 是否已全部成功（total <= 0 时为 false，与 [value] == 0.0 保持一致）。
  bool get isComplete => totalBytes > 0 && _done.length == _sizes.length;

  /// 已判定成功的片索引（无序，只读）。
  Set<int> get doneIndexes => Set<int>.unmodifiable(_done);

  /// 已判定失败的片索引（无序，只读）。
  Set<int> get failedIndexes => Set<int>.unmodifiable(_failed);

  /// 某片有了结论。[ok] 为 true 才计入已完成字节并推进 [value]；
  /// 为 false 只是登记失败，进度**原地不动**。
  ///
  /// 越界 index（负数或 >= 片数）静默忽略，不抛。
  /// 同一 index 重复上报只计一次（字节数来自集合，天然幂等）。
  void onChunkDone(int index, {required bool ok}) {
    if (!_isValid(index)) return;
    if (!ok) {
      onChunkFailed(index);
      return;
    }
    _failed.remove(index);
    _done.add(index);
  }

  /// 某片失败：不影响进度，只做记录。已成功的片再报失败也不回退。
  void onChunkFailed(int index) {
    if (!_isValid(index)) return;
    if (_done.contains(index)) return; // 只增不减：成功过就不再翻案
    _failed.add(index);
  }

  bool _isValid(int index) => index >= 0 && index < _sizes.length;

  static int _sum(List<int> sizes) {
    int sum = 0;
    for (final int size in sizes) {
      if (size > 0) sum += size;
    }
    return sum;
  }

  @override
  String toString() => 'UploadProgress($doneBytes/$totalBytes, '
      'value: ${value.toStringAsFixed(4)}, failed: $_failed)';
}

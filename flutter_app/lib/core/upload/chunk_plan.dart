// file: lib/core/upload/chunk_plan.dart

/// 一次上传的切片计划（纯数学，不涉及 IO）。
///
/// 区间约定（全文件统一）：
/// * 片索引是 **闭区间** `[0, count-1]`；
/// * 片 i 的字节区间是 **左闭右开** `[offsetOf(i), offsetOf(i) + sizeOf(i))`，
///   因此相邻片首尾相接、不重叠、不遗漏：[0, totalBytes) 恰好被覆盖一次。
///
/// 因为 [chunkSize] 需要校验，本类**不是** const 构造；用 `assert` 只能挡住 debug，
/// 用 `ArgumentError` 才是 release 也生效的契约。
class ChunkPlan {
  /// 总字节数。`<= 0` 视为"没有内容"，此时 [count] 为 0（不抛异常）。
  final int totalBytes;

  /// 每片字节数，必须 `> 0`，否则构造抛 [ArgumentError]。
  final int chunkSize;

  ChunkPlan({required this.totalBytes, required this.chunkSize}) {
    if (chunkSize <= 0) {
      throw ArgumentError.value(chunkSize, 'chunkSize', 'must be > 0');
    }
  }

  /// 片数 = `ceil(totalBytes / chunkSize)`。
  ///
  /// 用整数上取整 `(a + b - 1) ~/ b`，**不用** `(a / b).ceil()`：
  /// 后者先转 double，超过 2^53 的字节数（> 9 PB）会差 1。
  /// `totalBytes <= 0` 时返回 0。
  int get count {
    if (totalBytes <= 0) return 0;
    return (totalBytes + chunkSize - 1) ~/ chunkSize;
  }

  /// 第 [index] 片的起始字节偏移，`index` 取 **闭区间** `[0, count-1]`。
  /// 越界（含负数）返回 -1，不抛。
  int offsetOf(int index) {
    if (index < 0 || index >= count) return -1;
    return index * chunkSize;
  }

  /// 第 [index] 片的字节数，只有最后一片可能不满。越界返回 0，不抛。
  ///
  /// 实现上**只用 [offsetOf] 推导**（`min(chunkSize, totalBytes - offset)`），
  /// 保证与偏移量同源：`offsetOf(count-1) + sizeOf(count-1) == totalBytes` 恒成立，
  /// 不会在整除场景下把最后一片算成 0（只减法）或 chunkSize（只用乘法）。
  int sizeOf(int index) {
    if (index < 0 || index >= count) return 0;
    final int start = offsetOf(index);
    final int rest = totalBytes - start;
    return rest < chunkSize ? rest : chunkSize;
  }

  /// [index] 是否为最后一片。`count == 0` 时恒为 false。
  bool isLast(int index) => count > 0 && index == count - 1;

  /// 人类可读描述，便于日志/错误信息定位，不含 IO。
  String describe(int index) {
    if (index < 0 || index >= count) return 'chunk $index (out of range, count=$count)';
    return 'chunk $index/$count [${offsetOf(index)}, '
        '${offsetOf(index) + sizeOf(index)}) size=${sizeOf(index)}';
  }

  @override
  String toString() => 'ChunkPlan(totalBytes: $totalBytes, '
      'chunkSize: $chunkSize, count: $count)';
}

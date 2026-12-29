/// 记忆写入的五个拒绝码（契约 `04` §4.3.2、`09` §9.3.3）。
///
/// **闭集，不新增**。五个码分别对应五种「客户端该怎么处置」的行为差异：
/// 可重试（unavailable）、不重试需重读（conflict）、不重试需改内容（invalid）、
/// 不重试需改引用（unknown-commit）、不重试需人清理空间（storage-full）。
/// 把两种不同处置压成一个码，调用方就只能用一个策略对待所有失败——那等于没有策略。
///
/// `memory-invalid` 吸收路径错误（DeepSeekBot 把 MemoryPathError 降级成
/// invalid-input 的做法我们不复制，见 §4.3.2），所以路径不需要单独的码。
/// `memory-storage-full` 是唯一一个**调用方改内容也解决不了**的失败：盘满必须
/// 由人清理，塞进 `memory-unavailable` 会让「可原样重试」的死循环变成临时文件堆积。
library;

import 'memory_path_jail.dart';

enum MemoryErrorCode {
  /// 记忆根不存在、不可读写、persona 未初始化、IO 失败。
  /// 客户端处置：本轮不写记忆，会话继续；提示可重试。
  unavailable('memory-unavailable', retryable: true),

  /// 写锁拿不到、`revision` 不连续、基线不符、落盘期间被改、观察不稳定。
  /// 客户端处置：不重试写，重新读取后由发起方决定。
  conflict('memory-conflict', retryable: false),

  /// 路径非法、front-matter 非法、闭集越界、体积超限、含 NUL。
  /// 客户端处置：不重试，报给发起方修内容。
  invalid('memory-invalid', retryable: false),

  /// `sources` / `evidence_refs` 指向不存在的对象或 revision、回滚目标不存在。
  /// 客户端处置：不重试，报给发起方改引用。
  unknownCommit('memory-unknown-commit', retryable: false),

  /// 落盘 `ENOSPC` / `EDQUOT`（设备无空间、配额用尽），或临时文件写不满。
  /// 客户端处置：不重试，如实报「存储空间不足」并由界面给「去清理」入口；
  /// **不许把本次巩固结果当成功丢掉**。
  storageFull('memory-storage-full', retryable: false);

  const MemoryErrorCode(this.wire, {required this.retryable});

  /// 稳定字符串码。日志与测试都按它断言，不按枚举名。
  final String wire;

  /// 是否属于「可以原样重试」的失败。只有 IO 类是。
  final bool retryable;

  static MemoryErrorCode? tryParse(Object? value) {
    if (value is! String) return null;
    for (final MemoryErrorCode code in values) {
      if (code.wire == value) return code;
    }
    return null;
  }
}

/// 一次写入失败的完整描述。
///
/// 带 [detail] 是因为负例测试要能断言「是哪一项检查拒的」；但 detail 只允许
/// 放检查项的稳定标识与字段名，**不放文件正文**（日志纪律 L1）。
class MemoryWriteException implements Exception {
  const MemoryWriteException(
    this.code, {
    required this.detail,
    this.pathVerdict,
  });

  final MemoryErrorCode code;

  /// 稳定短标识，如 `field_missing:sources`、`revision_not_next:3!=4`。
  final String detail;

  /// 路径类失败时带上 jail 的判定，便于把负例写成表驱动测试。
  final MemoryPathVerdict? pathVerdict;

  @override
  String toString() => 'MemoryWriteException(${code.wire}: $detail)';
}

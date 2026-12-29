/// 日志落点（契约 `13` §13.2.1）。
///
/// 三态，缺一不可：
/// - [isPublic]：落在公共目录 `/storage/emulated/0/dshpartner/logs/`，
///   Agent 可以直接 `adb pull`——这是主路径。
/// - [isFallback]：公共目录不可写，回落到 App 私有目录。
///   这条回落是**可观测的**（字段要显示给用户），不是静默的：
///   静默回落会让「adb pull 拿不到日志」变成一个查不出原因的现象。
/// - 两者都不成立时（目录建不出来），`dirPath` 为空串、`isFallback` 为 true，
///   由调用方决定是否继续——日志设施失败不得阻断启动。
library;

bool Function()? _isPersonal;

/// 由版本入口校验身份后绑定一次。重建日志单例时仍读取同一安装状态。
void bindLogStorageEdition(bool Function() isPersonal) {
  if (_isPersonal != null) throw StateError('Log storage edition already bound');
  _isPersonal = isPersonal;
}

class LogStorage {
  /// 安装前和社区版只用私有目录。个人版仍需通过原生授权和写入探测。
  static bool get prefersPublicDirectory => _isPersonal?.call() ?? false;

  const LogStorage({
    required this.dirPath,
    required this.isPublic,
    required this.isFallback,
  });

  /// 最终使用的日志目录绝对路径。`LogStorage.unavailable` 时为空串。
  final String dirPath;

  /// 是否落在 adb 可达的公共目录。
  final bool isPublic;

  /// 是否用了回落路径（私有目录，或完全不可用）。
  final bool isFallback;

  /// 目录完全不可用时的状态。调用方必须据此写明「日志不可用」，
  /// 不能把失败当成「今天没有日志」。
  static const LogStorage unavailable = LogStorage(
    dirPath: '',
    isPublic: false,
    isFallback: true,
  );

  bool get isAvailable => dirPath.isNotEmpty;

  @override
  String toString() =>
      'LogStorage(dir=$dirPath, public=$isPublic, fallback=$isFallback)';
}

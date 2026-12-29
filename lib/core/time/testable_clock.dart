import 'package:flutter/foundation.dart';

/// 统一可偏移时钟（`V1.3-W5b`）。
///
/// - debug / test / profile 下允许通过 [setOffset]、[advance] 或 [setFixed] 推进时间，
///   以便测试跨自然日换代、00:00 日界调度等时间边界；
/// - release 构建（以及显式测试开启 release 保护时）**恒返回真实 `DateTime.now()`**，
///   完全忽略任何偏移与固定时间设置。
abstract final class TestableClock {
  static bool _releaseOverrideForTest = kReleaseMode;
  static Duration _offset = Duration.zero;
  static DateTime? _fixedNow;

  /// 是否处于 release 受保护模式（忽略一切时间偏移/固定值）。
  static bool get isReleaseProtected => kReleaseMode || _releaseOverrideForTest;

  /// 当前偏移量（release 受保护模式下恒为 `Duration.zero`）。
  static Duration get currentOffset =>
      isReleaseProtected ? Duration.zero : _offset;

  /// 读取当前时刻（本地时间；release 下恒等于 `DateTime.now()`）。
  static DateTime now() {
    if (isReleaseProtected) return DateTime.now();
    final DateTime? fixed = _fixedNow;
    if (fixed != null) return fixed;
    final DateTime real = DateTime.now();
    return _offset == Duration.zero ? real : real.add(_offset);
  }

  /// 设置相对系统时钟的时间偏移，并清除固定时间。
  static void setOffset(Duration offset) {
    if (isReleaseProtected) return;
    _fixedNow = null;
    _offset = offset;
  }

  /// 在当前偏移或固定时刻基础上向前/向后推进 [delta]。
  static void advance(Duration delta) {
    if (isReleaseProtected) return;
    final DateTime? fixed = _fixedNow;
    if (fixed != null) {
      _fixedNow = fixed.add(delta);
    } else {
      _offset += delta;
    }
  }

  /// 固定返回指定时间（清除偏移模式，直到调用 [setOffset] 或 [reset]）。
  static void setFixed(DateTime instant) {
    if (isReleaseProtected) return;
    _fixedNow = instant;
  }

  /// 清空偏移、固定时间及测试保护标记。
  static void reset() {
    _fixedNow = null;
    _offset = Duration.zero;
    _releaseOverrideForTest = kReleaseMode;
  }

  /// 仅供单元测试验证 release 模式防御边界。
  @visibleForTesting
  static void setReleaseModeForTest(bool releaseMode) {
    _releaseOverrideForTest = kReleaseMode || releaseMode;
  }
}

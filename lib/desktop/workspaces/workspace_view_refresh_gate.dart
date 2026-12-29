/// 判定一次后台读取的结果能否落到界面上。
///
/// 读取可能晚于发起时的状态返回：期间可能已开始或完成一次会改变状态的操作，
/// 也可能已有更新的读取成功或失败。这里只做先后判定，不持有任何界面状态，
/// 也不缓存任何内容。
final class WorkspaceViewRefreshGate {
  int _issued = 0;
  int _applied = 0;
  int _failed = 0;
  int _epoch = 0;

  /// 发起一次读取，记下本次次序与发起时的状态代次。
  ({int sequence, int epoch}) issue() {
    _issued++;
    return (sequence: _issued, epoch: _epoch);
  }

  /// 一次会改变后台状态的操作开始；此前发起的读取结果一律作废。
  void markMutation() {
    _epoch++;
  }

  /// 成功结果是否仍代表当前状态：期间没有操作，且不比已应用或已失败的读取更旧。
  bool commitSuccess({required int sequence, required int epoch}) {
    if (epoch != _epoch) return false;
    if (sequence <= _applied || sequence <= _failed) return false;
    _applied = sequence;
    return true;
  }

  /// 失败是否需要让界面作废：只接受比已应用和已失败都更新的失败。
  bool commitFailure({required int sequence, required int epoch}) {
    if (epoch != _epoch) return false;
    if (sequence <= _applied || sequence <= _failed) return false;
    _failed = sequence;
    return true;
  }
}

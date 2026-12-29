/// 进程级关怀展示绑定：把观察运行时的展示复查、回执与关闭能力暴露给对话结算层。
///
/// 由 `ObservationRuntime` 构造时自动注册、dispose 时注销（仅注销自己）。
/// 只持有函数闭包，不 import 运行时类，避免循环依赖。
library;

typedef CarePresentationCheck = bool Function(String decisionId);
typedef CarePresentationAck = void Function({
  required String decisionId,
  required String presentationRef,
  DateTime? shownAt,
});
typedef CarePresentationClose = void Function(
  String decisionId,
  String reason,
);

class CarePresentationBinding {
  const CarePresentationBinding({
    required this.checkPresentation,
    required this.acknowledge,
    required this.closeUnpresented,
  });

  final CarePresentationCheck checkPresentation;
  final CarePresentationAck acknowledge;
  final CarePresentationClose closeUnpresented;

  static CarePresentationBinding? _current;

  static CarePresentationBinding? get current => _current;

  static void register(CarePresentationBinding binding) {
    _current = binding;
  }

  static void unregister(CarePresentationBinding binding) {
    if (identical(_current, binding)) _current = null;
  }
}

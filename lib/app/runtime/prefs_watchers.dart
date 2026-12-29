/// 偏好热刷与短命观察器槽（W5-1 第 3 笔 3a 从 lib/main.dart 下沉）。
///
/// 这里的槽是进程内临时状态，不是偏好真源：偏好盘上值在
/// refreshHostAskDebounceSecondsFromPrefs 被调用时读入缓存。
library;

import '../../worker/host_session_observer.dart' show HostSessionObserver;

import './app_runtime_container.dart';

/// 从偏好重读审批防抖档位。
Future<void> refreshHostAskDebounceSecondsFromPrefs() =>
    AppRuntimeContainer.instance.refreshHostAskDebounceSecondsFromPrefs();

HostSessionObserver? _hostSessionObserver;

/// 进程级全域会话观察器实例的只读视图（契约 02 §2.8.6，V1.1-W4）。
///
/// 与远端端口同生共死；端口重建时必须先摘旧观察器再关旧端口，避免两代同时
/// 刷新同一批镜像。
HostSessionObserver? get hostSessionObserverInstance => _hostSessionObserver;

/// 装配点专用写入口。
void setHostSessionObserverInstance(HostSessionObserver? observer) {
  _hostSessionObserver = observer;
}

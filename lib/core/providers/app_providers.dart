/// 应用级 provider（sharedPreferences + 应用更新服务）。
///
/// ## 2026-11-11 修订：更新链路改为从 SymNex 原样搬入
///
/// 修前这里写着「旧文件还挂了 `appUpdateService` / `update_state_manager`
/// ——那是旧工程的自动更新链路。本工程的更新走 manifest 驱动的独立链路，
/// **不复用**旧那套，所以这里不提供它」。
///
/// **那个判断是错的**，而且代价很大：所谓「独立链路」实际是一个简化版
/// （只有一个开发自检面板，没有后台持久化、没有通知栏进度、没有断点续传
/// 的编排、没有自动安装、没有安装后自动拉起）。用户 2026-11-11 的原话：
///
/// > 「我们原本的那个更新体系做的跟个屎一样……最后实现的效果不是说做了
/// > 自己的适配，而是把一堆功能全部砍掉，做了一个简化版。我现在要求也是
/// > 源代码级别从那边抄过来，先抄过来完了以后再去后做后端接线。」
///
/// 所以本文件现在提供 `appUpdateServiceProvider`，与 SymNex 同名同位。
/// 更新相关的编排在 `lib/services/update/update_state_manager.dart`
/// （同样原样搬入）。
///
/// ## 为什么不是 `throw UnimplementedError` + override
///
/// 曾经那样写过，实测两条都失败：
///
/// 1. **override 数量不能变**：riverpod 3.x 断言
///    `_debugOverridesLength == overrides.length`。`getInstance()` 是异步的，
///    「等到实例再 add」会让第二次 build 的 overrides 数量比第一次多一条
///    → 抛 `Tried to change the number of overrides` → 整屏红。
/// 2. **不能塞占位对象**：`overrideWithValue` 要求实参是该 provider 的
///    精确类型（`SharedPreferences` 是 final 类，造不出替身）。
///
/// 所以改成**同步缓存 + 自带默认实现**：
///
/// - `lib/main.dart` 在 `runApp` 之前已经 await 过 `getInstance()`
///   （它的 `_prefs` 由 `AppLogger` 初始化链带出），把实例塞进下面的
///   `SharedPreferencesCache`；
/// - 本 provider 读缓存，**读不到才抛**——那说明启动链真的没初始化，
///   属于必须暴露的装配错误，不该静默。
library;

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../services/app_update_service.dart';
import '../../services/update/update_state_manager.dart';

/// 进程级 `SharedPreferences` 缓存（由 `main.dart` 在 `runApp` 前写入）。
///
/// ## 为什么用可变静态字段而不是 provider override
///
/// 见文件头：override 数量不能变、类型不能替身。而这个值在
/// `runApp` 之前就已确定、之后不再变，用静态字段表达最直接，
/// 也避免 provider 层出现异步。
abstract final class SharedPreferencesCache {
  SharedPreferencesCache._();

  /// 已初始化的实例。`main.dart` 的启动链负责写入。
  static SharedPreferences? instance;

  /// 取实例；未初始化时抛（明确失败，不返回假对象）。
  static SharedPreferences require() {
    final SharedPreferences? p = instance;
    if (p == null) {
      throw StateError(
        'SharedPreferences 未初始化：main.dart 的启动链必须在 runApp 之前'
        ' 调用 SharedPreferencesCache.instance = await SharedPreferences.getInstance()',
      );
    }
    return p;
  }
}

/// 已初始化的 `SharedPreferences`。
final sharedPreferencesProvider = Provider<SharedPreferences>((Ref ref) {
  return SharedPreferencesCache.require();
});

/// 应用更新服务（2026-11-11 从 SymNex `app_providers.dart` 原样搬入）。
///
/// SymNex 的版本会从 `secureStorageProvider` 读 Gitee token（私有仓库下载
/// 要带 `access_token`）。本工程没有 secureStorage，也不打算为「读一个
/// 公开仓库的 release」引入它——用户已裁定更新源走 **Gitee 公开 API**，
/// 公开仓库的 release 下载不需要 token。所以这里不传 `readTestToken`，
/// 其余构造与 SymNex 一致。
final appUpdateServiceProvider = Provider<AppUpdateService>((ref) {
  return AppUpdateService();
});

/// 更新编排层（2026-11-11 从 SymNex `app_providers.dart` 原样搬入）。
///
/// `init()` 是 async，fire-and-forget；manager 内部自己处理锁恢复。
/// 与 SymNex 逐字一致——包括「不 await init」这个选择：等待它会把
/// provider 的首次读取变成阻塞点，而锁恢复是后台动作。
final updateStateManagerProvider = Provider<UpdateStateManager>((ref) {
  final manager = UpdateStateManager(ref: ref);
  manager.init();
  ref.onDispose(manager.dispose);
  return manager;
});

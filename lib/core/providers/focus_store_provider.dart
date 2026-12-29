/// 专注存储 provider（2026-11-10）。
///
/// ## 为什么单独一个文件
///
/// `FocusSessionStore` 要同时拿两个库（伙伴域 + 任务域），构造是
/// `FocusSessionStore(partnerDatabase: ..., taskDatabase: ...)`。
/// 这是**进程级单例**（双落点必须唯一）：两处各建一个会让
/// 「累计值写哪一份」变成两个答案。
///
/// 所以由 `home_shell.dart` 构造一次并 override 进来。
library;

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/db/focus_session_store.dart';

/// 专注会话存储（进程级单例）。
final focusSessionStoreProvider = Provider<FocusSessionStore>((Ref ref) {
  throw UnimplementedError(
    'focusSessionStoreProvider 必须由 ProviderScope.overrides 注入'
    '（见 lib/app/home_shell.dart，用 partnerDataLayer 的两个库构造一次）',
  );
});

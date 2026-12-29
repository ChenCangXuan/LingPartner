/// 收件箱起轮触发点的零参入口（W5-1 第 3 笔 3e-1 从 `lib/main.dart` 下沉）。
///
/// 触发点只认一条链：唤醒实现固定为本进程轻量层的 `wakeFromInboxLightweight`。
/// 入口文件与对话页都不再各自绑定一次 `onWake`——绑定点只在这里。
library;

import 'lightweight_runner.dart' as lightweight_runner;

/// 把收件箱起轮触发点交给轻量层（进程级一条链，后装配者负责起轮）。
void ensureLightweightAttentionTurnTrigger() =>
    lightweight_runner.ensureLightweightAttentionTurnTrigger(
      onWake: lightweight_runner.wakeFromInboxLightweight,
    );

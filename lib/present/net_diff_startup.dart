/// 启动后首次进伙伴域时补一次净差基线（契约 04 §4.3.7 的第一处观察点；G6-3）。
///
/// ## 为什么需要这一处
///
/// 净差观察器有三个观察点：会话轮开始前（已接）、**启动后首次进伙伴域**、
/// **巩固开始前**。只接会话轮那一处时，冷启之后到第一轮对话之间发生在盘上的
/// 改动永远不会作为「新增 / 变化」被看见：基线要等下一次会话轮才建，于是
/// 「装完之后第一次打开、手改了一篇笔记」这类改动被静默吞掉。
///
/// ## 三条不变式
///
/// 1. **每个人格进程内只补一次**：入口挂在 `AppShell.initState`，热重启或重复
///    挂载都会再调一次；多补一次就把同一个改动记成两条净差事件（§9.5.2 的重复
///    通知只能靠下一轮零净差自然消解，白噪声不必主动制造）。**补成功才记账**：
///    失败的人格下次挂载会重试，否则本进程再也没有第二次机会（D118）。
/// 2. **逐个人格独立**：一个人格失败只记一行 WARN 继续下一个人格，绝不冒泡——
///    启动路径上的附加观察不该把 App 启动拖进错误分支。
/// 3. **只观察、不注入**：这里不产出任何提示词副作用，结果只落基线与事件。
library;

import 'package:dshpartner/core/logging/app_logger.dart';
import 'package:dshpartner/data/memory/net_diff_observer.dart';
import 'package:dshpartner/data/partner_data_layer.dart';

/// 本进程里已经补过启动基线的人格（[resetNetDiffStartupForTesting] 会清掉它）。
///
/// 以前这里是单个 bool，**先置位再观察**：一旦首次观察失败，本进程再也不会
/// 给这一人格补基线，只能等会话轮那次兜底（D118）。改成按人格记账后，
/// 成功才记、失败不记，下次挂载自然会重试。
final Set<String> _donePersonas = <String>{};

/// 启动后首次进伙伴域时补一次净差基线（幂等；数据层为空时直接返回）。
///
/// [observerFactory] 只给测试用：不给时按数据层现造一个观察器。
Future<void> ensureNetDiffBaselineOnce({
  required PartnerDataLayer? layer,
  NetDiffObserver Function(PartnerDataLayer layer)? observerFactory,
}) async {
  final PartnerDataLayer? effective = layer;
  // 数据层没就绪时一个人格都不记，等就绪后的那次调用再补。
  if (effective == null) return;
  final NetDiffObserver observer =
      observerFactory?.call(effective) ??
      NetDiffObserver(
        store: effective.memoryStore,
        db: effective.partnerDatabase,
      );
  final DateTime now = DateTime.now();
  // 逐个人格串行（本波不并发跑多个人格）。
  for (final String personaKey in effective.personaKeys) {
    if (_donePersonas.contains(personaKey)) continue;
    try {
      await observer.observe(personaKey: personaKey, now: now);
    } catch (error) {
      // 失败**不记**：下次挂载会重试这一人格。
      AppLogger.instance.w(
        '启动后首次净差基线失败，这一人格跳过 error=${error.runtimeType}',
        tag: LogTag.db,
      );
      continue;
    }
    _donePersonas.add(personaKey);
  }
}

/// 测试用：清掉「已经补过」的人格集合（生产不调）。
void resetNetDiffStartupForTesting() {
  _donePersonas.clear();
}

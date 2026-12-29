/// 生产装配登记处（契约 `04` §4.7.9「诊断面指哪一份装配」）。
///
/// ## 这个文件补的是什么
///
/// §4.7.9 要求：任何自检面板、探针页、调试页都必须**消费同一份装配产物**，
/// 不得另起一个只供自己看的装配实例。并且诊断面**按 `personaKey` 绑定**——
/// 显示该 persona **最近一次真正跑过一轮对话**的装配结果，并标出是哪个入口那次。
///
/// 修前 `RouterProbePanel` 只有一个 `RouterAssembly?` 入参，而 `DevHomePage`
/// 自己在 `initState` 里 `RouterAssembler.assemble` 一份只给面板看的结果。
/// 两份装配各自读配置、各自建端口，于是诊断面报的是「另一套对象」的结论：
/// 真实链路可能装得好好的，面板报 `no-backup-port`；反过来也一样。
///
/// ## 为什么记的是「跑过一轮」而不是「装配过一次」
///
/// 生产装配点不止一个（轻量层提交入口、伙伴会话页入口各一次），所以
/// 「最近一次 `assemble`」不等于「生产那一次」——单入口时看着对，多入口时
/// 会把另一个会话的装配结果当成自己的。判据因此只能是「真的用于跑过对话」，
/// 而这件事只有 runner 知道：它在 `respond` 返回之后登记。
///
/// ## 依赖方向
///
/// 本文件只依赖 `flutter/foundation` 与 `router_assembler.dart`，
/// **不引 `lib/app/` 与 `lib/ui/`**：登记处是 router 侧的事实，
/// 诊断面是它的读者，反过来不成立。
library;

import 'package:flutter/foundation.dart';

import 'router_assembler.dart';

/// 装配入口的稳定码（闭集）。
///
/// **为什么是常量而不是枚举**：入口码要进日志、进诊断行、进报告，
/// 字符串是它唯一的形态；给一份 `enum` 再 `name` 出来只会多一层映射。
/// 闭集由本类给出，新增入口必须在这里登记——散着造词等于没有闭集。
abstract final class AssemblyEntry {
  /// 原生轻量层提交入口（`lib/main.dart` 的 `_handleLightweightSubmit`）。
  static const String lightweight = 'lightweight';

  /// 伙伴完整对话页入口（`lib/ui/partner_conversation_page.dart`）。
  static const String conversationPage = 'conversation-page';

  /// 闭集全集，供测试与门禁比对。
  static const Set<String> all = <String>{lightweight, conversationPage};
}

/// 一次「真跑过一轮」的装配记录。
///
/// 前四个字段是诊断面读装配时的全部事实：**谁的**（[personaKey]）、
/// **哪个入口**（[entry]）、**那份装配**（[assembly]）、**什么时候**（[at]）。
/// 后两个（[foldWriteBackFailed] / [foldWriteBackStatusCode]）是同一轮
/// **折叠写回**的结论：装配就绪只说明「线接上了」，写回成功才说明
/// 「这次折叠真的完成了」（契约 `04` §4.7.9）。
///
/// **两者都只是结构化事实**：不存用户正文、不存回复、不存密钥、不存异常字符串。
class ProductionAssemblyRecord {
  const ProductionAssemblyRecord({
    required this.personaKey,
    required this.entry,
    required this.assembly,
    required this.at,
    this.foldWriteBackFailed = false,
    this.foldWriteBackStatusCode,
    this.reusedFrom,
  });

  /// 这份装配服务的人格。
  final String personaKey;

  /// 这一轮是哪个入口跑的（[AssemblyEntry] 的闭集之一）。
  final String entry;

  /// 生产入口交给 runner 的那一份装配结果（**同一个实例**，不拷贝）。
  final RouterAssembly assembly;

  /// 这一轮开始的时刻（runner 侧的 `now`）。
  final DateTime at;

  /// 本轮**折叠产物**没有落库 —— 即「本次折叠未完成」（契约 `04` §4.7.9）。
  ///
  /// **默认 false 不等于「已写回」**：写回发生在 `respond` 与落库之后，
  /// 这个值只由 [ProductionAssemblyLedger.recordFoldWriteBack] 回填。
  /// 未经 runner 的登记（调试面板、单测）保持默认，诊断面读到的就是
  /// 「这一轮没有写回结论」。
  final bool foldWriteBackFailed;

  /// [foldWriteBackFailed] 的稳定码；写回成功或没有结论时为 null。
  ///
  /// 闭集与 `PartnerReply.writeBackStatusCode` 同源：
  /// `session-history-write-failed` / `session-history-write-blocked`。
  final String? foldWriteBackStatusCode;

  /// 这个实例最初是**哪个入口**建起来的（W4-2 池化后才可能非 null）。
  ///
  /// 池化让两个装配点共用同一实例：谁先 `acquire` 谁建，后来的复用者
  /// （[entry] 与它不同）在这里看到别人的入口码。**只进台账，不进诊断面**
  /// ——诊断面这一轮仍只读 [entry]（`router_probe_panel.dart` 不在白名单）。
  ///
  /// 与 [entry] 相同、或本实例没经过池（单测直造）时为 null：
  /// 「复用自自己」不是事实。
  final String? reusedFrom;

  /// 写回状态的结构化单行：`ok` 或 `failed code=<稳定码>`。
  ///
  /// **只出稳定码**：不带正文、不带异常字符串。诊断面、`toString()` 与日志
  /// 共用这一份措辞——各写一套（一处 `failed`、一处 `write-failed`）
  /// 就等于闭集不存在。
  String get foldWriteBackStatus {
    if (!foldWriteBackFailed) return 'ok';
    final String? code = foldWriteBackStatusCode;
    return code == null ? 'failed' : 'failed code=$code';
  }

  /// 只给结构化事实：没有正文、没有密钥、没有异常字符串。
  @override
  String toString() =>
      'ProductionAssemblyRecord(personaKey: $personaKey, entry: $entry, '
      'ready: ${assembly.isReady}, reason: ${assembly.reason}, '
      'fold: ${assembly.foldUnavailableReason}, '
      'foldWriteBack: $foldWriteBackStatus, at: ${at.toIso8601String()})';
}

/// 生产装配登记处（单例；监听方是诊断面）。
///
/// **按 `personaKey` 建索引**：同一人格覆盖上一条（最近一次赢），
/// 不同人格互不覆盖——人格之间是独立的两条对话线，混在一起就会
/// 「A 会话的诊断读到 B 会话的装配」。
///
/// **它只增删内存态，不落盘**：装配结果里持有仓储与端口实例，
/// 序列化它既没有意义也不可能；进程重启后「还没跑过一轮」就是事实，
/// 诊断面如实显示「尚未装配」。
class ProductionAssemblyLedger extends ChangeNotifier {
  ProductionAssemblyLedger._();

  /// 进程内唯一实例。诊断面与生产入口都只认它。
  static final ProductionAssemblyLedger shared = ProductionAssemblyLedger._();

  final Map<String, ProductionAssemblyRecord> _records =
      <String, ProductionAssemblyRecord>{};

  String? Function(String personaKey, String sessionId)? _runnerOrigin;

  /// 进程内唯一的运行器池首次创建时绑定。池尚未创建时没有可复用的入口。
  /// 仅持有查询方法，换配置、释放或清空池后仍按结算时的池内容判断。
  void bindRunnerOrigin(String? Function(String, String) lookup) {
    _runnerOrigin ??= lookup;
  }

  /// 仅跨入口复用时标记来源，不把未声明入口的实例算作复用。
  String? reusedFrom(String personaKey, String sessionId, String entry) {
    final origin = _runnerOrigin?.call(personaKey, sessionId);
    return origin == null || origin.isEmpty || origin == entry ? null : origin;
  }

  /// 测试钩子：置位后**下一次** [recordFoldWriteBack] 抛错（**只给测试用**）。
  ///
  /// 它存在的唯一理由是那条判据「登记失败不得影响回复」需要一个真的会抛的
  /// 登记处——把「不会抛」当成「抛了也没关系」来断言，等于没验。生产路径上
  /// 永远为 false。
  bool _failNextFoldWriteBack = false;

  /// 让下一次 [recordFoldWriteBack] 抛错（**只给测试用**）。
  @visibleForTesting
  void debugFailNextFoldWriteBack() => _failNextFoldWriteBack = true;

  /// 登记一轮**已经跑完**（`respond` 已返回）的装配。
  ///
  /// 覆盖而不是追加：诊断面要的是「最近一次」，历史留在这里没有读者，
  /// 而且装配结果持有仓储实例，攒着不放就是泄漏。
  void recordRound({
    required String personaKey,
    required String entry,
    required RouterAssembly assembly,
    required DateTime at,
    String? reusedFrom,
  }) {
    _records[personaKey] = ProductionAssemblyRecord(
      personaKey: personaKey,
      entry: entry,
      assembly: assembly,
      at: at,
      reusedFrom: reusedFrom,
    );
    notifyListeners();
  }

  /// 给**最近一次真跑过一轮**的记录回填折叠写回结论（契约 `04` §4.7.9）。
  ///
  /// ## 为什么不复用 [recordRound]
  ///
  /// 写回结论是**同一轮的第二段事实**：装配在 `respond` 之前就有，写回要到
  /// 落库之后才知道。让登记处再收一次 `recordRound` 会伪造一次「又跑了一轮」
  /// ——诊断面要的「最近一次」就变成了同一轮的重复登记，入口码与时刻也会
  /// 被重写。所以这里只**原地更新两个字段**，其余字段一个字节不动。
  ///
  /// ## 匹配键是 persona + entry（不是只有 persona）
  ///
  /// 两条生产入口（轻量层 / 完整对话页）各自跑各自的轮次，装配端口注入并不
  /// 相同。人格相同但入口不同，说明这条写回结论来自**另一条链路那一轮**——
  /// 把它写进当前记录就把两轮的事实拼成了一条假记录。因此：
  ///
  /// - 该 persona 没有记录 → 什么都不做（**不创建记录**：没跑过一轮就是没跑过，
  ///   一次写回结论不能凭空造出「已装配」）；
  /// - 记录存在但入口码不同 → 什么都不做（返回 false，调用方据此留痕）；
  /// - 其余情况原地替换两个字段并通知监听方。
  ///
  /// 返回是否真的写进去了。**不抛**：调用方是对话收尾路径，登记失败不该
  /// 影响回复（runner 侧另有 try/catch 兜底）。
  bool recordFoldWriteBack({
    required String personaKey,
    required String entry,
    required bool failed,
    String? statusCode,
  }) {
    if (_failNextFoldWriteBack) {
      _failNextFoldWriteBack = false;
      throw StateError('debug-fail-next-fold-write-back');
    }
    final ProductionAssemblyRecord? current = _records[personaKey];
    if (current == null) return false;
    if (current.entry != entry) return false;
    _records[personaKey] = ProductionAssemblyRecord(
      personaKey: current.personaKey,
      entry: current.entry,
      assembly: current.assembly,
      at: current.at,
      foldWriteBackFailed: failed,
      // 成功必须清掉码：失败必带码、成功必为空，二者的区分在
      // [ProductionAssemblyRecord.foldWriteBackFailed] 上。
      // 失败但调用方没给码时保留 null——本层不编造稳定码。
      foldWriteBackStatusCode: failed ? statusCode : null,
      reusedFrom: current.reusedFrom,
    );
    notifyListeners();
    return true;
  }

  /// 该人格最近一次真跑过一轮的装配；没跑过时返回 null。
  ///
  /// null **只有一个含义**：这个 persona 还没有跑完过一轮对话——
  /// 诊断面据此显示「未装配」，不许把它读成「折叠已接线」。
  ProductionAssemblyRecord? latestFor(String personaKey) =>
      _records[personaKey];

  /// 清空（**只给测试用**）。
  ///
  /// 单例的进程内状态会被用例之间互相污染：上一条用例登记了记录，
  /// 下一条「没有记录时显示未装配」就会假红。测试必须在 setUp 里调它。
  void reset() {
    _records.clear();
    _failNextFoldWriteBack = false;
    notifyListeners();
  }
}

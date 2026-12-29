/// 派活选模不得改写宿主默认模型：调用前快照、调用后按需写回（契约 `02` §2.4.4）。
///
/// ## 这个守卫为什么必须存在
///
/// 宿主 `session/selectModel` 在每次成功选模后都会**无条件**把这次选择存成「下一个
/// 会话的默认」（`void ctx.agentDefaultModel.saveSelection(selected).catch(...)`，写的是
/// profile 的 `agent-default-model` patch entry）。入参 schema 里没有「不要存默认」
/// 的开关，返回体也只有 `{selected}`。
///
/// 于是每一次带模型派活都在悄悄改掉用户在自己电脑上的默认模型：之后用户在电脑上
/// 新建的每一个会话、以及每一批没指定模型的派活，全都跑在我们顺手写进去的那个
/// 模型上。**这不是余额问题，也不是默认模型就该跟着变**——是我们自己的调用改了
/// 用户的全局设置。
///
/// 所以只能在我们这一侧堵：**调用前记下当前默认，调用后如果发现默认被改成了我们
/// 这一次写的那一个，就把它写回去**。写回走宿主已有的 `settings/mutate`
/// （`agent-default-model` 段的 `provider` / `model` / `reasoningEffort` 三个字段
/// 都是 `volatile`，可实时改）。
///
/// ## 四条判定（少一条就会误写或漏写）
///
/// 1. **快照读不到就不管**：读失败返回 null，`apply` 照常走，选模结果不受影响。
/// 2. **「是不是我们改的」只比 provider + model，不比档位**：宿主写入时若请求没带
///    档位就不会写这一栏，比档位会把「我们改的」误判成「别人改的」，于是漏还原。
/// 3. **窗口内没变成我们写的那一个，就一律不动**：宿主那次 `saveSelection` 是
///    `void` 后台任务，RPC 返回时磁盘上很可能还没写完，所以要在 `verifyWindow`
///    内轮询 `readDefault`。窗口走完仍不匹配 = 不是我们改的（或别人又改了）→
///    写回就是拿一份过期快照去覆盖别人的选择。
/// 4. **快照与本次请求同值时不写盘**：原本就是同一个默认，没必要写，也不该制造
///    一次 revision 跳动。「同值」按第 2 条的口径只比 provider + model。
///
/// **本文件的任何失败路径都只记一行日志、绝不向外抛**：默认模型没还原是「设置被
/// 改了」，抛异常会让整条派活失败——那是比降级更坏的结果（与
/// `model_selection_port.dart` 的收口口径一致）。
library;

// `mutateSettings` 挂在 `extension FeaturesApi on DshClient` 上，所以扩展名也要显式
// show：只 show `DshClient` 的话扩展成员不可见。
import 'package:dsh_client/dsh_client.dart'
    show DshClient, FeaturesApi, ModelSelection, SettingsOp;

import '../core/logging/app_logger.dart';

/// 宿主 `deepseek-ai/dsh-agent-default-model` 的 profile entry id。
///
/// **这是宿主自己的段，不是我们自己的配置段**：`settings/mutate` 按这个命名空间
/// 写，宿主才会在下一个会话建起来时读到。改名等于写到别处去。
const String kAgentDefaultModelNamespace = 'agent-default-model';

/// 一次「默认模型」快照。
///
/// 字段都可空：宿主没设默认（或该 profile 还没写过这一行）时三者全空，这种快照
/// **不能拿来写回**（写回去等于凭空造一个默认），所以带 [isPresent]。
class ModelDefaultSnapshot {
  const ModelDefaultSnapshot({this.provider, this.model, this.reasoningEffort});

  final String? provider;
  final String? model;

  /// 默认档位。**不参与「是不是我们改的」判定**（只用来写回）。
  final String? reasoningEffort;

  /// provider 与 model 都在，才是一份可写回的快照。
  bool get isPresent => provider != null && model != null;

  @override
  String toString() =>
      'ModelDefaultSnapshot(${provider ?? '-'}/${model ?? '-'}'
      '${reasoningEffort == null ? '' : ' ($reasoningEffort)'})';
}

/// 把一份快照翻译成 `settings/mutate` 的三个路径操作。
///
/// **档位为空时用 `unset` 而不是 set(null)**：set 一个 null 会把「这一栏没有值」
/// 写成「这一栏的值是空」，宿主读回来是空串而不是缺省。
///
/// 快照不完整（没有 provider / model）时返回空列表：调用方据此跳过写盘，
/// **不猜一个值写进去**。
List<SettingsOp> defaultModelOps(ModelDefaultSnapshot snapshot) {
  final String? provider = snapshot.provider;
  final String? model = snapshot.model;
  if (provider == null || model == null) return const <SettingsOp>[];
  final String? effort = snapshot.reasoningEffort;
  return <SettingsOp>[
    SettingsOp.set(<String>['provider'], provider),
    SettingsOp.set(<String>['model'], model),
    if (effort != null)
      SettingsOp.set(<String>['reasoningEffort'], effort)
    else
      SettingsOp.unset(<String>['reasoningEffort']),
  ];
}

/// 宿主默认模型的快照-还原守卫。
///
/// 两个依赖（读默认 / 写默认）由构造注入，时间来源（`sleep`）也注入：这样守卫本身
/// 可以**纯逻辑**地被测到（不起 Flutter 引擎、不碰 wire、不真等 2 秒），生产实现见
/// [DshModelDefaultGuard]。
class ModelDefaultGuard {
  ModelDefaultGuard({
    required this.readDefault,
    required this.writeDefault,
    this.verifyWindow = const Duration(seconds: 2),
    this.pollInterval = const Duration(milliseconds: 150),
    Future<void> Function(Duration)? sleep,
  }) : _sleep = sleep ?? _realSleep;

  /// 真实现：本文件唯一一处真等待。测试一律注入假 `sleep`（禁真 sleep）。
  static Future<void> _realSleep(Duration duration) =>
      Future<void>.delayed(duration);

  /// 读当前默认（生产实现是 `DshClient.listModels().defaultSelection`）。
  final Future<ModelSelection?> Function() readDefault;

  /// 写回一份快照（生产实现是 `DshClient.mutateSettings`）。
  final Future<void> Function(ModelDefaultSnapshot snapshot) writeDefault;

  /// 轮询上限。宿主那次存默认是后台任务，这个窗口只用来等它落盘。
  final Duration verifyWindow;

  /// 轮询间隔。
  final Duration pollInterval;

  final Future<void> Function(Duration) _sleep;

  /// 取一份快照。读不到返回 null（= 本次不管，不影响选模）。
  ///
  /// 返回 null 的两种情形：宿主根本没给默认（`defaultSelection` 为 null），或读取
  /// 失败。两者对守卫的处理相同——**没有可信的快照就不许写回**。
  Future<ModelDefaultSnapshot?> snapshot() async {
    try {
      final ModelSelection? current = await readDefault();
      if (current == null) return null;
      return ModelDefaultSnapshot(
        provider: current.provider,
        model: current.model,
        reasoningEffort: current.reasoningEffort,
      );
    } catch (error) {
      final String failureKind = error.runtimeType.toString();
      AppLogger.instance.w(
        '读宿主默认模型失败（$failureKind），本次派活不做默认模型守卫',
        tag: LogTag.model,
      );
      return null;
    }
  }

  /// 调 `selectModel` 之后调用：若默认被改成了 [applied] 就写回 [snapshot]。
  ///
  /// 返回值只表示「有没有写回」，**与本次选模生效与否无关**——那两个布尔讲的是
  /// 「这个会话的模型换没换成功」，与「用户默认有没有被写回」是两件事。
  ///
  /// 任何失败只记一行日志，返回 false，绝不抛。
  Future<bool> restoreIfRewritten({
    required ModelSelection applied,
    required ModelDefaultSnapshot snapshot,
  }) async {
    if (!snapshot.isPresent) return false;
    try {
      if (snapshot.provider == applied.provider &&
          snapshot.model == applied.model) {
        // 原本就是同一个默认：不写盘（写一次只会推进 revision，什么也没修）。
        return true;
      }
      final bool rewritten = await _waitUntilRewritten(applied);
      if (!rewritten) return false;
      await writeDefault(snapshot);
      AppLogger.instance.i(
        '派活选模把宿主默认模型改成了 ${applied.provider}/${applied.model}，'
        '已写回 ${snapshot.provider}/${snapshot.model}',
        tag: LogTag.model,
      );
      return true;
    } catch (error) {
      final String failureKind = error.runtimeType.toString();
      AppLogger.instance.w(
        '写回宿主默认模型失败（$failureKind），本次派活照常继续',
        tag: LogTag.model,
      );
      return false;
    }
  }

  /// 轮询到默认等于 [applied] 为止，最多 [verifyWindow]。
  ///
  /// **只比 provider + model**：宿主写入时若请求没带档位就不会写那一栏，比档位会把
  /// 「我们改的」判成「别人改的」。
  ///
  /// 读失败**不算「没被改」也不算「被改了」**：继续在窗口内重试，窗口走完仍没确认
  /// 匹配就返回 false（宁可不写，也不拿过期快照覆盖别人的选择）。
  Future<bool> _waitUntilRewritten(ModelSelection applied) async {
    final int attempts = _attempts;
    bool loggedReadFailure = false;
    for (int attempt = 0; attempt < attempts; attempt++) {
      if (attempt > 0) {
        await _sleep(pollInterval);
      }
      final ModelSelection? current;
      try {
        current = await readDefault();
      } catch (error) {
        if (!loggedReadFailure) {
          loggedReadFailure = true;
          final String failureKind = error.runtimeType.toString();
          AppLogger.instance.w(
            '轮询宿主默认模型失败（$failureKind），继续在窗口内重试',
            tag: LogTag.model,
          );
        }
        continue;
      }
      if (current != null &&
          current.provider == applied.provider &&
          current.model == applied.model) {
        return true;
      }
    }
    return false;
  }

  /// 窗口内最多读几次 = ceil(verifyWindow / pollInterval)，至少 1 次。
  ///
  /// 用整数微秒做上取整而不是浮点除法：2000 / 150 = 13.33，取整成 13 会少等一次，
  /// 浮点误差则会多等一次。
  int get _attempts {
    final int window = verifyWindow.inMicroseconds;
    final int interval = pollInterval.inMicroseconds;
    if (window <= 0 || interval <= 0) return 1;
    final int attempts = (window + interval - 1) ~/ interval;
    return attempts < 1 ? 1 : attempts;
  }
}

/// 宿主实现：读默认走 `session/modelCatalog` 的 `default`，写回走 `settings/mutate`。
///
/// 两者都是**实时值**：目录每次读都问一次宿主（客户端不缓存），写回直接落 profile。
class DshModelDefaultGuard extends ModelDefaultGuard {
  DshModelDefaultGuard._({
    required super.readDefault,
    required super.writeDefault,
    super.verifyWindow,
    super.pollInterval,
    super.sleep,
  });

  factory DshModelDefaultGuard(
    DshClient client, {
    Duration verifyWindow = const Duration(seconds: 2),
    Duration pollInterval = const Duration(milliseconds: 150),
    Future<void> Function(Duration)? sleep,
  }) {
    return DshModelDefaultGuard._(
      readDefault: () async => (await client.listModels()).defaultSelection,
      writeDefault: (ModelDefaultSnapshot snapshot) async {
        final List<SettingsOp> ops = defaultModelOps(snapshot);
        // 快照不完整时不写：凭空造一个默认比不还原更坏。
        if (ops.isEmpty) return;
        await client.mutateSettings(kAgentDefaultModelNamespace, ops);
      },
      verifyWindow: verifyWindow,
      pollInterval: pollInterval,
      sleep: sleep,
    );
  }
}

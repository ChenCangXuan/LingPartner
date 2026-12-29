/// Router 工具面的公共接口（契约 `docs/spec/06-工具面.md` §6.2.1，闭集 T1–T15（T6 退役空号））。
///
/// **为什么单独一个文件**：工具面有两个消费者——工具实现（`lib/router/tools/`）
/// 与 Router 循环（`lib/router/router_loop.dart`）。两边必须对同一个类型达成
/// 一致，否则「工具清单」与「模型看到的 schema」会各写一份，RW-25 的判据
/// （工具清单快照）就没有唯一来源。
///
/// 三条设计约束：
/// 1. **工具是壳侧 Dart 方法**，不是 DSH 工具。这里的 `invoke` 只能调壳侧的
///    领域服务；它拿不到 shell、文件系统、网络（RW-2）。
/// 2. **闭集**：`family` 只允许 T1–T15（T6 退役）。新增族属于契约变更，要先改 `docs/spec/06-工具面.md` §6.2.1。
/// 3. **结果结构固定**：`payload` + `error` + `draft`。`draft` 是 compute 类工具
///    的中间草稿（§2.2.2B：结果 + 完整草稿），空列表表示该工具不产出草稿。
library;

import 'model_request.dart' show ModelContentPart;

/// 工具结果。
///
/// 失败**不抛异常**：模型按 JSON 理解错误并自行纠正，抛异常会中断整轮对话。
/// 这是与内部服务调用最大的差别——内部调用失败要中断，模型可见的失败要回话。
class ToolResult {
  const ToolResult._(this.payload, this.error, this.draft, this.contentParts);

  const ToolResult.ok(
    Map<String, Object?> payload, {
    List<String> draft = const <String>[],
    List<ModelContentPart> contentParts = const <ModelContentPart>[],
  }) : this._(payload, null, draft, contentParts);

  /// 失败结果恒无内容块：失败要说的是一句话，不是一张图。
  const ToolResult.fail(String error, {List<String> draft = const <String>[]})
    : this._(null, error, draft, const <ModelContentPart>[]);

  /// 带 payload 的失败：动作没做成，但「为什么没做成」有可读的结构化细节。
  ///
  /// 典型是 `screen_read` 要了截图却拿不到（`screen_image_unreadable`）：这一屏的
  /// 元素清单照样读到了，把它一起丢掉等于让模型连屏上有哪些按钮都不知道，
  /// 白白多读一次。`ok` 仍为假——失败就是失败，不因为带了 payload 就变成功。
  const ToolResult.softFail(
    String error,
    Map<String, Object?> payload, {
    List<String> draft = const <String>[],
  }) : this._(payload, error, draft, const <ModelContentPart>[]);

  /// 成功时的返回值（必须是 JSON 可编码的 Map）。
  final Map<String, Object?>? payload;

  /// 失败原因（稳定错误码或一句话说明）；成功时为 null。
  final String? error;

  /// 中间草稿：每一步的中间值、循环迭代记录、被淘汰的候选（§2.2.2B）。
  final List<String> draft;

  /// 随结果一起回灌给模型的多模态内容块（目前只有 `screen_read` 的截图）。
  ///
  /// 不进 [toJson]：payload 是给模型读的 JSON 文本，图片块走 `ModelMessage.parts`
  /// 单独一条通道，否则 base64 会挤在文本里被切成一堆 token。
  ///
  /// 有内容块时，Router 回灌的那条工具消息**必须是「文本块 + 图片块」**：
  /// `ModelMessage.toJson` 在 parts 非空时用 parts 整体替换 content，只挂图片块
  /// 会让 elements / screenId 这些模型真正要读的字段整体消失（见 router_loop.dart）。
  final List<ModelContentPart> contentParts;

  bool get ok => error == null;

  Map<String, Object?> toJson() => <String, Object?>{
    'ok': ok,
    if (payload != null) 'result': payload,
    if (error != null) 'error': error,
    if (draft.isNotEmpty) 'draft': draft,
  };
}

/// 把工具结果组装成回灌给模型的内容块。
///
/// 纯文本结果返回空列表：`ModelMessage.tool` 走原来的字符串通道，形状一点不变。
/// 带图结果返回「文本块 + 图片块」，**文本块必须在前、且必须是 [encodedResult]**：
/// `ModelMessage.toJson` 在 parts 非空时用 parts 整体替换 content，只挂图片块会让
/// elements / screenId / truncated 这些模型真正要读的字段在下一轮请求里整体消失。
///
/// 单独抽成纯函数是为了能被直接断言（`test/router/tool_image_parts_test.dart`）：
/// 这段顺序错了不会崩、只会让模型「看着图猜界面」，是最难在联调里发现的那类错。
List<ModelContentPart> toolResultParts(ToolResult result, String encodedResult) {
  if (result.contentParts.isEmpty) return const <ModelContentPart>[];
  return <ModelContentPart>[
    ModelContentPart.text(encodedResult),
    ...result.contentParts,
  ];
}

/// 工具规格（同时是给模型的 function schema 与工具清单的一行）。
class ToolSpec {
  const ToolSpec({
    required this.name,
    required this.family,
    required this.description,
    this.parameters = const <String, Object?>{},
  });

  /// 模型调用时使用的名字（稳定，改动即破坏历史 transcript 的兼容性）。
  final String name;

  /// 工具族，闭集 `T1`–`T15`（T6 退役空号；`docs/spec/06-工具面.md` §6.2.1 表）。
  final String family;

  final String description;

  /// JSON Schema（`type: object` 的参数表）。
  final Map<String, Object?> parameters;

  /// OpenAI 兼容的 function tool 形状。
  Map<String, Object?> toJson() => <String, Object?>{
    'type': 'function',
    'function': <String, Object?>{
      'name': name,
      'description': description,
      'parameters': parameters.isEmpty
          ? const <String, Object?>{
              'type': 'object',
              'properties': <String, Object?>{},
            }
          : parameters,
    },
  };
}

/// 一个工具族实现。
abstract class RouterTool {
  ToolSpec get spec;

  /// 执行。实现必须自行把异常转成 [ToolResult.fail]——契约要求模型看得见失败，
  /// 而不是整轮崩掉。
  Future<ToolResult> invoke(Map<String, Object?> arguments);
}

/// 工具注册表。**闭集**：不在表里的名字一律 `unknown_tool`。
class RouterToolRegistry {
  RouterToolRegistry(Iterable<RouterTool> tools)
    : _byName = <String, RouterTool>{
        for (final RouterTool tool in tools) tool.spec.name: tool,
      };

  final Map<String, RouterTool> _byName;

  /// 工具清单（按族号 + 名字排序，保证同一集合在任何构造顺序下输出相同）。
  List<ToolSpec> get specs {
    final List<ToolSpec> out = _byName.values
        .map((RouterTool t) => t.spec)
        .toList(growable: false)
      ..sort((ToolSpec a, ToolSpec b) {
        final int byFamily = a.family.compareTo(b.family);
        if (byFamily != 0) return byFamily;
        return a.name.compareTo(b.name);
      });
    return out;
  }

  Set<String> get families =>
      <String>{for (final ToolSpec spec in specs) spec.family};

  bool contains(String name) => _byName.containsKey(name);

  Future<ToolResult> invoke(String name, Map<String, Object?> arguments) async {
    final RouterTool? tool = _byName[name];
    if (tool == null) {
      return ToolResult.fail('unknown_tool:$name');
    }
    try {
      return await tool.invoke(arguments);
    } catch (error) {
      // 只回类型名，不回异常正文：异常正文可能含路径或用户正文（`09` 证据纪律）。
      return ToolResult.fail('tool_error:${error.runtimeType}');
    }
  }
}

/// 工具族号的闭集（本工程自有设计；`docs/spec/06-工具面.md` §6.2.1）。
///
/// 族号空间固定 15 个（T1–T15）。`compute`（T6）是**退役空号**：族号留在
/// [all] 里（闭集不动、不得复用），但永远不挂工具；凡「每族至少一个工具」
/// 「族集合等于 all」一类断言，都必须先减去 [retired]。
abstract final class RouterToolFamilies {
  static const String taskCrud = 'T1';
  static const String recordCrud = 'T2';
  static const String query = 'T3';
  static const String reminder = 'T4';
  static const String memory = 'T5';
  static const String compute = 'T6';
  static const String time = 'T7';
  static const String assignment = 'T8';
  static const String outreach = 'T9';
  static const String session = 'T10';
  static const String routine = 'T11';
  static const String model = 'T12';
  static const String portrait = 'T13';
  static const String person = 'T14';
  static const String context = 'T15';

  static const List<String> all = <String>[
    taskCrud,
    recordCrud,
    query,
    reminder,
    memory,
    compute,
    time,
    assignment,
    outreach,
    session,
    routine,
    model,
    portrait,
    person,
    context,
  ];

  /// 退役族号：在 [all] 里，但工具数恒为 0。
  ///
  /// 用显式清单而不是在断言里写死 'T6'：加一族或退一族时只改这一处，
  /// 断言不用跟着改字符串。
  static const List<String> retired = <String>[compute];

  static bool isKnown(String family) => all.contains(family);

  /// 是否退役空号（该族不许有工具）。
  static bool isRetired(String family) => retired.contains(family);
}

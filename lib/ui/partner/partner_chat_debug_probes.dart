/// 开发期验证入口：写链探针与待答卡预览。
///
/// 从 lib/ui/partner_conversation_page.dart 拆出（P3 笔 6）。这两件事都是
/// 「让人在界面上手动制造一次真实事件」，与业务状态机无关，故单独成文件，
/// 由薄壳在 debug 菜单里调。
///
/// ## 为什么只在 debug 包出现
///
/// 真实条目要求宿主侧真的发起一次审批或提问（契约 02 §2.5.9），视觉走查
/// 不能等它。放纯展示数据，点作答仍走真实回投路径，桥为 null 时如实报
/// 「没送出去」。release 包不该有这两个入口。
library;

import 'dart:async';

import '../../business/task_domain_executor.dart';
import '../../remote/host_ask_bridge.dart';
import '../../present/bridge_protocol.dart';
import '../../present/lightweight_summary_text.dart';
import '../../writechain/payload_hash.dart';
import '../partner_write_flow.dart';
import 'partner_chat_controller.dart';
import 'partner_chat_view_models.dart';

/// 探针是否正在跑（防重入；只在 debug 菜单入口用，不参与渲染）。
bool _writeChainProbeRunning = false;

/// 写链验证：造一条固定的任务提案，走「提案 → 确认卡 → 确认 → 落库 → 回执」。
///
/// **它不是模型发起的写入**：本波不做 function-call 集成，W2 之后由模型工具面
/// 调同一个 [PartnerWriteFlow]，届时只删菜单入口（契约 07 §7.6 附注）。
Future<void> verifyWriteChain(PartnerChatController controller) async {
  if (_writeChainProbeRunning) return;
  _writeChainProbeRunning = true;
  String userLine = '';
  ConfirmCardState? card;
  try {
    final PartnerWriteFlow? flow = await controller.ensureWriteFlow();
    if (flow == null) {
      userLine = '数据层没起来，验证入口走不了写链。';
    } else {
      card = await flow.propose(
        <FrozenStep>[
          FrozenStep(
            stepIndex: 0,
            domain: TaskDomainExecutor.domainKey,
            module: 'task',
            operation: 'create',
            payload: <String, Object?>{
              'title': '写链验证 ${DateTime.now().millisecondsSinceEpoch}',
              'content': '这条任务由开发期验证入口创建，用于走通'
                  '「模型发起写入 → 确认卡 → 确认 → 落库 → 回执」链路。',
            },
          ),
        ],
        jailRoot: controller.workspaceRoot,
      );
      userLine = '我想创建一个任务。确认前不落任何数据——你确认后我再执行。';
      // **把摘要下发到轻量层**（07 §7.4.1 第 4 个成员）。
      //
      // 修前这条链完全不存在：Kotlin 侧没有第 4 个成员的实现，Dart 侧也没有
      // 任何地方把 ConfirmCardSummary 变成一句可下发的话。于是用户在轻量层里
      // 永远看不到「有东西等你确认」。
      //
      // **不 await、不阻断**：摘要显示失败不该让确认卡建不出来
      // （轻量层可能根本没打开，那是正常状态）。
      unawaited(const ChannelConfirmSummarySink()
          .showConfirmSummary(LightweightSummaryText.of(card.summary)));
    }
  } catch (e) {
    userLine = '验证入口失败（${e.runtimeType}）。';
  }
  _writeChainProbeRunning = false;
  if (!controller.attached) return;
  controller.appendMessage(
    PartnerMessage(text: userLine, fromPartner: true, card: card),
  );
  controller.scrollToBottom();
}

/// 预览待答卡：把审批与提问两条 pending 条目摆到界面上。
///
/// **为什么只造 pending 两条**：页面不再渲染卡片后，已答与失效两态没有落点。
void previewHostAsk(PartnerChatController controller) {
  final DateTime now = DateTime.now();
  controller.devPreviewAsks.value = <HostAskEntry>[
    HostAskEntry(
      request: HostAskRequest(
        eventId: 'dev-preview-approval',
        sessionId: controller.sessionId,
        kind: HostAskKind.approval,
        receivedAt: now,
        toolName: 'bash',
        reason: '要在工作区里跑一条命令',
      ),
    ),
    HostAskEntry(
      request: HostAskRequest(
        eventId: 'dev-preview-question',
        sessionId: controller.sessionId,
        kind: HostAskKind.question,
        receivedAt: now,
        questions: const <HostAskQuestion>[
          HostAskQuestion(
            id: 'q1',
            question: '你要的是哪一份记录？',
            header: '选记录',
            detail: '上个月和本周各有一份，我不确定你说的是哪一份。',
            options: <HostAskOption>[
              HostAskOption(label: '上个月的', description: '按月归档的那份'),
              HostAskOption(label: '本周的'),
            ],
          ),
        ],
      ),
    ),
  ];
  controller.scrollToBottom();
}

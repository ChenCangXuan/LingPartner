/// T8 第八个工具：伙伴替用户回答澄清提问（契约 `06` §6.2.2、`02` §2.5.9）。
///
/// 硬拦截在工具层做，判定发生在端口调用之前：执行审批一律拒，高危提问一律拒。
/// 通过之后才回投；成功会向主对话投一条带依据的审计提醒。
library;

import '../../remote/host_ask_bridge.dart' show HostAskAnswer;
import '../event_batch.dart' show AttentionKind;
import '../tool_api.dart';
import '../attention_inbox.dart' show AttentionInbox;
import 'domain_ports.dart' show DomainFailure;
import 'host_question_port_impl.dart' show refuseReason;
import 'host_question_ports.dart'
    show HostAskPendingView, HostQuestionOutcome, HostQuestionPort;
import 'tool_support.dart';

abstract final class HostQuestionToolNames {
  static const String answer = 'answer_host_question';
}

/// 构建「伙伴代答」工具。端口由装配层注入，缺席时用诚实失败实现。
List<RouterTool> buildHostQuestionTools({
  required HostQuestionPort port,
}) => <RouterTool>[
  FnRouterTool(
    spec: ToolSpec(
      name: HostQuestionToolNames.answer,
      family: RouterToolFamilies.assignment,
      description:
          '替用户回答一条澄清提问。只接受提问，不接受执行审批；'
          '涉及资金、删除、对外发送等不可逆后果的提问也会被拒。'
          '必须有受信任的当前委托；rationale 仅作审计说明，不构成授权。',
      parameters: toolParams(
        <String, Map<String, Object?>>{
          'eventId': param('string', '待答条目的事件 id'),
          'answers': <String, Object?>{
            'type': 'array',
            'description': '逐题作答；每项含 questionId、selected、custom',
            'items': <String, Object?>{
              'type': 'object',
              'properties': <String, Object?>{
                'questionId': <String, Object?>{'type': 'string'},
                'selected': <String, Object?>{
                  'type': 'array',
                  'items': <String, Object?>{'type': 'string'},
                },
                'custom': <String, Object?>{'type': 'string'},
              },
              'required': <String>['questionId', 'selected'],
            },
          },
          'rationale': param('string', '审计说明（选填，不构成授权）'),
        },
        required: const <String>['eventId', 'answers'],
      ),
    ),
    handler: (Map<String, Object?> args) async {
      final String eventId = ToolArgs.needString(args, 'eventId');
      final List<HostAskAnswer> answers = _parseAnswers(
        ToolArgs.needList(args, 'answers'),
      );
      final String? rationale = ToolArgs.optString(args, 'rationale');

      // 硬拦截：先查条目、先判风险，端口调用一律排在后面。
      final HostAskPendingView? view = await port.pending(eventId);
      if (view == null) throw const DomainFailure('not_found');
      final String? hardReason = refuseReason(view);
      if (hardReason != null) throw DomainFailure(hardReason);
      if (view.proxyRefuseReason != null) {
        throw DomainFailure(view.proxyRefuseReason!);
      }

      final HostQuestionOutcome outcome = await port.answer(
        eventId: eventId,
        answers: answers,
        rationale: rationale,
      );
      final String rationaleText =
          (rationale == null || rationale.trim().isEmpty)
          ? '未写依据'
          : rationale.trim();
      final String auditLead = outcome.confirmed ? '伙伴代答' : '伙伴已提交回答，等待宿主确认';
      AttentionInbox.instance.offerText(
        id: 'host-ask-proxied-$eventId',
        // 用 systemHealth 而不是 observationSegment：后者在
        // `test/router/outreach_queue_gate_test.dart::V22-c` 里是**集合相等**
        // 断言（观察段只允许 runner 与会话观察器两处生产点），代答审计不是
        // 观察段，混进去会让那条门禁变红；systemHealth 是「引擎/网络/壳侧
        // 状态告知」这一档，审计提醒正属于此类，且它没有唯一性约束。
        kind: AttentionKind.systemHealth,
        text: '$auditLead：${outcome.answeredLabel}（依据：$rationaleText）',
        urgent: false,
      );
      return ToolResult.ok(<String, Object?>{
        'eventId': outcome.eventId,
        'sessionId': outcome.sessionId,
        'answeredLabel': outcome.answeredLabel,
        'kind': outcome.kind,
        'confirmed': outcome.confirmed,
        'state': outcome.confirmed
            ? 'answered'
            : 'submitted_pending_confirmation',
        'audit': rationaleText,
      });
    },
  ),
];

/// 从工具入参解析逐题作答；形状不对就抛 [ArgumentErrorLite]（稳定码）。
List<HostAskAnswer> _parseAnswers(List<Object?> raw) {
  final List<HostAskAnswer> out = <HostAskAnswer>[];
  for (final Object? item in raw) {
    if (item is! Map<String, Object?>) {
      throw const ArgumentErrorLite(ToolErrorCodes.badArgument, 'answers');
    }
    final String questionId = ToolArgs.needString(item, 'questionId');
    final Object? selectedRaw = item['selected'];
    final List<Object?> selectedList = switch (selectedRaw) {
      null => const <Object?>[],
      List<Object?>() => selectedRaw,
      _ => throw const ArgumentErrorLite(
        ToolErrorCodes.badArgument,
        'selected',
      ),
    };
    out.add(
      HostAskAnswer(
        questionId: questionId,
        selected: <String>[for (final Object? v in selectedList) v.toString()],
        custom: ToolArgs.optString(item, 'custom'),
      ),
    );
  }
  if (out.isEmpty) {
    throw const ArgumentErrorLite(ToolErrorCodes.badArgument, 'answers 为空');
  }
  return out;
}

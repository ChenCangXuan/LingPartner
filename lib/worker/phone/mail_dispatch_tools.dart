import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../../router/tool_api.dart';
import '../../router/tools/tool_support.dart';
import '../../writechain/payload_hash.dart' show CanonicalJson;
import '../local/agent_types.dart';
import '../local/local_tool.dart';
import 'mail_accounts.dart';
import 'mail_arguments.dart';
import 'mail_execution_gate.dart';
import 'mail_execution_ledger.dart';
import 'mail_service.dart';
import 'phone_carrier.dart';
import 'phone_tool_families.dart';
import 'phone_tool_support.dart';

typedef MailResolve = Future<MailAccess> Function(Map<String, Object?> args);
typedef MailAuthorizeSend = Future<MailExecutionAuthorization> Function({
  required MailAccountRecord account,
  required List<String> recipients,
  required String subject,
});

class _MailActionTool implements LocalTool {
  _MailActionTool({required this.spec, required this.handler});

  @override
  final ToolSpec spec;
  final Future<ToolResult> Function(
    String toolCallId,
    Map<String, Object?> args,
  )
  handler;

  @override
  ToolExecutionMode get executionMode => ToolExecutionMode.sequential;

  @override
  bool get isInteractive => false;

  @override
  bool get terminatesTurn => false;

  @override
  Map<String, Object?> prepareArguments(Map<String, Object?> args) => args;

  @override
  Future<ToolResult> execute(
    String toolCallId,
    Map<String, Object?> params, {
    AbortSignal? signal,
    AgentToolContext? context,
  }) async {
    try {
      return await handler(toolCallId, params);
    } on ArgumentErrorLite catch (error) {
      return ToolResult.fail(error.message);
    }
  }
}

List<LocalTool> buildOutboundMailTools({
  required MailService service,
  required MailResolve resolve,
  required PhoneCarrier carrier,
  required MailAuthorizeSend authorizeSend,
  required MailRateLimiter limiter,
  required MailExecutionGate executionGate,
}) {
  Future<List<MailAttachmentInput>> loadAttachments(
    Map<String, Object?> args,
  ) async {
    final List<String> ids = ToolArgs.optIds(args, 'attachments');
    if (ids.length > 10) {
      throw const ArgumentErrorLite(
        ToolErrorCodes.badArgument,
        'attachments 最多 10 个',
      );
    }
    final List<MailAttachmentInput> out = <MailAttachmentInput>[];
    for (final String fileId in ids) {
      if (!fileId.startsWith('fil_')) {
        throw const ArgumentErrorLite(
          ToolErrorCodes.badArgument,
          'attachments 的每一项必须是 file_list / file_search 返回的 fileId',
        );
      }
      final CarrierResult result = await carrier.fileBytes(
        fileId: fileId,
        maxBytes: kMailMaxBytes,
      );
      if (result is CarrierFailure) {
        throw MailToolFailure(result.code, result.hint);
      }
      final CarrierOk ok = result as CarrierOk;
      final Object? encoded = ok.payload['base64'];
      if (encoded is! String || encoded.isEmpty) {
        throw const MailToolFailure(PhoneToolCodes.mailNotFound, '读不到文件字节');
      }
      out.add(
        MailAttachmentInput(
          filename: ok.payload['name'] is String
              ? ok.payload['name'] as String
              : fileId,
          mime: ok.payload['mime'] is String
              ? ok.payload['mime'] as String
              : 'application/octet-stream',
          bytes: base64Decode(encoded),
        ),
      );
    }
    return out;
  }

  Future<ToolResult> executeAction({
    required MailAccess access,
    required String actionId,
    required String recipientDigest,
    required String contentVersion,
    required Future<MailExecutionAuthorization> Function() authorize,
    required Future<MailSendOutcome> Function() dispatch,
    required MailArchivePayload payload,
    int bccCount = 0,
  }) async {
    final String accountId = access.account.accountId;
    final MailActionIntent intent = MailActionIntent(
      actionId: actionId,
      accountId: accountId,
      deviceId: await executionGate.ledger.resolveDeviceId(),
      verb: payload.verb,
      recipientDigest: recipientDigest,
      contentVersion: contentVersion,
    );
    final MailExecutionRunResult run = await executionGate.execute(
      intent: intent,
      authorize: authorize,
      beforeDispatch: () => _admitRateLimit(limiter, accountId),
      dispatch: () => _sendTransport(dispatch),
      repairArchive: _archiveRepair(
        service: service,
        account: access.account,
        password: access.password,
        payload: payload,
      ),
    );
    return _executionResult(run, bccCount: bccCount);
  }

  Map<String, Object?> stringArray(String description) => <String, Object?>{
    'type': 'array',
    'description': description,
    'items': <String, Object?>{'type': 'string'},
  };

  final Map<String, Object?> actionIdSchema = param(
    'string',
    '同一次外发重试必须沿用；省略时使用本次工具调用 ID',
  );

  return <LocalTool>[
    _MailActionTool(
      spec: ToolSpec(
        name: PhoneToolNames.mailSend,
        family: PhoneToolFamilies.mail,
        description: '发一封新邮件。发件人只能是账号自己；新收件人会弹一次确认卡。',
        parameters: toolParams(
          <String, Map<String, Object?>>{
            'account': param('string', '账号 ID；省略用默认账号'),
            'to': stringArray('收件人地址，1-50 个，只接受 local@domain'),
            'cc': stringArray('抄送，0-50 个'),
            'bcc': stringArray('密送，0-50 个'),
            'subject': param('string', '主题，1-300 字符，不能含换行'),
            'body': param('string', '正文，1-100000 字符'),
            'bodyFormat': <String, Object?>{
              'type': 'string',
              'description': '正文格式，默认 text',
              'enum': <String>['text', 'html'],
            },
            'attachments': stringArray(
              '附件 fileId，0-10 个，须来自最近一次 file_list / file_search',
            ),
            'actionId': actionIdSchema,
          },
          required: <String>['to', 'subject', 'body'],
        ),
      ),
      handler: (String toolCallId, Map<String, Object?> args) async {
        final MailAccess ctx = await resolve(args);
        final List<String> to = _addresses(args, 'to', 1, 50);
        final List<String> cc = _addresses(args, 'cc', 0, 50);
        final List<String> bcc = _addresses(args, 'bcc', 0, 50);
        final String subject = _subject(args);
        final String body = _body(args);
        final String format = ToolArgs.optEnum(
          args,
          'bodyFormat',
          const <String>['text', 'html'],
          'text',
        )!;
        final List<MailAttachmentInput> attachments = await loadAttachments(
          args,
        );
        final MailOutgoing outgoing = MailOutgoing(
          to: to,
          cc: cc,
          bcc: bcc,
          subject: subject,
          body: body,
          bodyFormat: format,
          attachments: attachments,
        );
        if (outgoing.totalBytes > kMailMaxBytes) {
          throw const MailToolFailure(
            PhoneToolCodes.mailAttachmentTooLarge,
            '单封总大小超过 20 MiB，请减少附件',
          );
        }
        final String actionId = _actionIdOf(args, toolCallId);
        final String recipientDigest = _recipientDigest(
          to: to,
          cc: cc,
          bcc: bcc,
        );
        final String contentVersion = _contentVersion(<String, Object?>{
          'verb': 'send',
          'accountId': ctx.account.accountId,
          'to': _normalizeAddresses(to),
          'cc': _normalizeAddresses(cc),
          'bcc': _normalizeAddresses(bcc),
          'subject': subject,
          'body': body,
          'bodyFormat': format,
          'attachments': _attachmentFacts(attachments),
        });
        final List<String> recipients = <String>[...to, ...cc, ...bcc];
        return executeAction(
          access: ctx,
          actionId: actionId,
          recipientDigest: recipientDigest,
          contentVersion: contentVersion,
          authorize: () => authorizeSend(
            account: ctx.account,
            recipients: recipients,
            subject: subject,
          ),
          dispatch: () => service.send(
            account: ctx.account,
            password: ctx.password,
            message: outgoing,
          ),
          payload: MailArchivePayload(verb: 'send', outgoing: outgoing),
          bccCount: bcc.length,
        );
      },
    ),
    _MailActionTool(
      spec: ToolSpec(
        name: PhoneToolNames.mailReply,
        family: PhoneToolFamilies.mail,
        description: '回复一封邮件。收件人从原邮件取，线程头也从原邮件取。',
        parameters: toolParams(
          <String, Map<String, Object?>>{
            'mailId': param('string', '原邮件 ID，前缀 mai_'),
            'body': param('string', '正文，1-100000 字符'),
            'replyAll': param('boolean', '是否回复全部，默认 false'),
            'quoteOriginal': param('boolean', '是否附原文纯文本，默认 true'),
            'attachments': stringArray('附件 fileId，0-10 个'),
            'actionId': actionIdSchema,
          },
          required: <String>['mailId', 'body'],
        ),
      ),
      handler: (String toolCallId, Map<String, Object?> args) async {
        final MailAccess ctx = await resolve(args);
        final MailIdParts id = requireMailId(args, ctx.account);
        final String body = _body(args);
        final List<MailAttachmentInput> attachments = await loadAttachments(
          args,
        );
        final bool replyAll = ToolArgs.optBool(args, 'replyAll', false);
        final bool quoteOriginal = ToolArgs.optBool(
          args,
          'quoteOriginal',
          true,
        );
        final String actionId = _actionIdOf(args, toolCallId);
        final String contentVersion = _contentVersion(<String, Object?>{
          'verb': 'reply',
          'accountId': ctx.account.accountId,
          'mailId': id.encode(),
          'body': body,
          'replyAll': replyAll,
          'quoteOriginal': quoteOriginal,
          'attachments': _attachmentFacts(attachments),
        });
        final MailActionLedger ledger = executionGate.ledger;
        final MailActionRecord? existing = await ledger.find(actionId);
        // 重放终态只需账本摘要。需要投递时，确认和发送使用同一份收件人快照。
        final ({String subject, List<String> recipients})? reply;
        final bool needsCurrentReply =
            existing == null ||
            (existing.accountId == ctx.account.accountId &&
                existing.verb == 'reply' &&
                existing.contentVersion == contentVersion &&
                (existing.state == MailExecutionState.prepared ||
                    existing.state == MailExecutionState.pendingApproval ||
                    existing.state == MailExecutionState.authorized));
        if (needsCurrentReply) {
          final MailBodyView original = await service.read(
            account: ctx.account,
            password: ctx.password,
            id: id,
            maxChars: 1,
            includeHtml: false,
          );
          if (original.senderAddress.trim().isEmpty) {
            throw const MailToolFailure(
              PhoneToolCodes.mailNotFound,
              '原邮件没有可回复的发件人',
            );
          }
          final List<String> recipients = _replyRecipients(
            account: ctx.account,
            source: original,
            replyAll: replyAll,
          );
          reply = (subject: original.subject, recipients: recipients);
        } else {
          reply = null;
        }
        return executeAction(
          access: ctx,
          actionId: actionId,
          recipientDigest: reply == null
              ? existing!.recipientDigest
              : _recipientDigest(to: reply.recipients),
          contentVersion: contentVersion,
          authorize: () async {
            final ({String subject, List<String> recipients}) source = reply!;
            return authorizeSend(
              account: ctx.account,
              recipients: List<String>.of(source.recipients),
              subject: source.subject,
            );
          },
          dispatch: () {
            final List<String> recipients = List<String>.of(reply!.recipients);
            final MailService current = service;
            if (current is MailRecipientBoundReplyService) {
              return (current as MailRecipientBoundReplyService).replyBound(
                account: ctx.account,
                password: ctx.password,
                id: id,
                body: body,
                replyAll: replyAll,
                quoteOriginal: quoteOriginal,
                attachments: attachments,
                expectedRecipients: recipients,
              );
            }
            return service.reply(
              account: ctx.account,
              password: ctx.password,
              id: id,
              body: body,
              replyAll: replyAll,
              quoteOriginal: quoteOriginal,
              attachments: attachments,
            );
          },
          payload: MailArchivePayload(
            verb: 'reply',
            originalId: id,
            body: body,
            replyAll: replyAll,
            quoteOriginal: quoteOriginal,
            attachments: attachments,
          ),
        );
      },
    ),
    _MailActionTool(
      spec: ToolSpec(
        name: PhoneToolNames.mailForward,
        family: PhoneToolFamilies.mail,
        description: '转发一封邮件。原附件默认随转发重发，总量超限时显式置 false。',
        parameters: toolParams(
          <String, Map<String, Object?>>{
            'mailId': param('string', '原邮件 ID，前缀 mai_'),
            'to': stringArray('收件人地址，1-50 个'),
            'cc': stringArray('抄送，0-50 个'),
            'body': param('string', '正文，可空'),
            'includeOriginalAttachments': param('boolean', '是否带上原附件，默认 true'),
            'attachments': stringArray('追加附件 fileId，0-10 个'),
            'actionId': actionIdSchema,
          },
          required: <String>['mailId', 'to'],
        ),
      ),
      handler: (String toolCallId, Map<String, Object?> args) async {
        final MailAccess ctx = await resolve(args);
        final MailIdParts id = requireMailId(args, ctx.account);
        final List<String> to = _addresses(args, 'to', 1, 50);
        final List<String> cc = _addresses(args, 'cc', 0, 50);
        final String body = ToolArgs.optString(args, 'body') ?? '';
        if (body.length > 100000) {
          throw const ArgumentErrorLite(
            ToolErrorCodes.badArgument,
            'body 最长 100000 字符',
          );
        }
        final List<MailAttachmentInput> attachments = await loadAttachments(
          args,
        );
        final bool includeOriginalAttachments = ToolArgs.optBool(
          args,
          'includeOriginalAttachments',
          true,
        );
        final String actionId = _actionIdOf(args, toolCallId);
        final String recipientDigest = _recipientDigest(to: to, cc: cc);
        final String contentVersion = _contentVersion(<String, Object?>{
          'verb': 'forward',
          'accountId': ctx.account.accountId,
          'mailId': id.encode(),
          'to': _normalizeAddresses(to),
          'cc': _normalizeAddresses(cc),
          'body': body,
          'includeOriginalAttachments': includeOriginalAttachments,
          'attachments': _attachmentFacts(attachments),
        });
        MailBodyView? original;
        return executeAction(
          access: ctx,
          actionId: actionId,
          recipientDigest: recipientDigest,
          contentVersion: contentVersion,
          authorize: () async {
            original ??= await service.read(
              account: ctx.account,
              password: ctx.password,
              id: id,
              maxChars: 1,
              includeHtml: false,
            );
            return authorizeSend(
              account: ctx.account,
              recipients: _normalizeAddresses(<String>[...to, ...cc]),
              subject: original!.subject,
            );
          },
          dispatch: () => service.forward(
            account: ctx.account,
            password: ctx.password,
            id: id,
            to: to,
            cc: cc,
            body: body,
            includeOriginalAttachments: includeOriginalAttachments,
            attachments: attachments,
          ),
          payload: MailArchivePayload(
            verb: 'forward',
            originalId: id,
            to: to,
            cc: cc,
            body: body,
            includeOriginalAttachments: includeOriginalAttachments,
            attachments: attachments,
          ),
        );
      },
    ),
  ];
}

String _actionIdOf(Map<String, Object?> args, String toolCallId) {
  final String? explicit = ToolArgs.optString(args, 'actionId');
  if (explicit != null && explicit.trim().isNotEmpty) return explicit.trim();
  final String fallback = toolCallId.trim();
  return fallback.isEmpty ? 'tool:anonymous' : 'tool:$fallback';
}

Future<String?> _admitRateLimit(
  MailRateLimiter limiter,
  String accountId,
) async => limiter.take(accountId) ? null : PhoneToolCodes.mailRateLimited;

Future<MailExecutionTransportResult> _sendTransport(
  Future<MailSendOutcome> Function() call,
) async {
  final MailSendOutcome outcome;
  try {
    outcome = await call();
  } on MailToolFailure catch (error) {
    if (error.code == PhoneToolCodes.mailAuthFailed) {
      throw MailSendRejectedException(error.hint ?? error.code);
    }
    rethrow;
  }
  return _transportOf(outcome);
}

MailExecutionTransportResult _transportOf(MailSendOutcome outcome) =>
    MailExecutionTransportResult(
      state: outcome.state,
      messageId: outcome.messageId,
      acceptedAt: outcome.acceptedAt,
      archived: outcome.archived,
      declineReason: outcome.declineReason,
      archiveFailure: outcome.archiveFailure,
    );

Future<MailExecutionTransportResult> Function(String?)? _archiveRepair({
  required MailService service,
  required MailAccountRecord account,
  required String password,
  required MailArchivePayload payload,
}) {
  final MailService current = service;
  if (current is! MailArchiveRecovery) return null;
  final MailArchiveRecovery recovery = current as MailArchiveRecovery;
  return (String? messageId) async {
    if (messageId == null || messageId.isEmpty) {
      return const MailExecutionTransportResult(
        state: 'sent',
        archived: false,
        archiveFailure: 'message_id_missing',
      );
    }
    final MailSendOutcome outcome = await recovery.archiveOnly(
      account: account,
      password: password,
      payload: payload,
      messageId: messageId,
    );
    return _transportOf(outcome);
  };
}

ToolResult _executionResult(MailExecutionRunResult run, {int bccCount = 0}) {
  final MailActionRecord record = run.record;
  final Map<String, Object?> payload = <String, Object?>{
    'actionId': record.actionId,
    'state': record.state.wire,
    'serviceAccepted': record.state.hasServiceAcceptance,
    'archived': record.archived,
    'receiptConfirmed': record.state == MailExecutionState.receiptConfirmed,
    'contentVersion': record.contentVersion,
    'remainingUses': record.remainingUses,
    if (record.messageId != null) 'messageId': record.messageId,
    if (record.acceptedAt != null) 'acceptedAt': record.acceptedAt,
    if (record.reasonCode != null) 'reasonCode': record.reasonCode,
    if (record.archiveFailure != null) 'archiveFailure': record.archiveFailure,
    if (run.blockedCode != null) 'blockedReason': run.blockedCode,
    if (bccCount > 0) 'bccCount': bccCount,
  };
  if (run.blockedCode != null) {
    return ToolResult.softFail(run.blockedCode!, payload);
  }
  return switch (record.state) {
    MailExecutionState.serviceAccepted ||
    MailExecutionState.archiveFailed ||
    MailExecutionState.archived ||
    MailExecutionState.receiptConfirmed => ToolResult.ok(payload),
    MailExecutionState.unknown => ToolResult.softFail(
      'mail_send_unknown',
      payload,
    ),
    MailExecutionState.declined => ToolResult.softFail(
      'mail_declined:${record.reasonCode ?? 'unknown'}',
      payload,
    ),
    MailExecutionState.pendingApproval || MailExecutionState.prepared =>
      ToolResult.softFail('mail_approval_pending', payload),
    MailExecutionState.cancelled => ToolResult.softFail(
      'mail_send_cancelled',
      payload,
    ),
    MailExecutionState.authorized || MailExecutionState.submitting =>
      ToolResult.softFail('mail_action_in_progress', payload),
  };
}

String _contentVersion(Object value) => sha256
    .convert(
      utf8.encode(
        CanonicalJson.encode(<String, Object?>{'v': 1, 'content': value}),
      ),
    )
    .toString();

String _recipientDigest({
  required List<String> to,
  List<String> cc = const <String>[],
  List<String> bcc = const <String>[],
}) => sha256
    .convert(
      utf8.encode(
        CanonicalJson.encode(<String, Object?>{
          'v': 1,
          'to': _normalizeAddresses(to),
          'cc': _normalizeAddresses(cc),
          'bcc': _normalizeAddresses(bcc),
        }),
      ),
    )
    .toString();

List<String> _normalizeAddresses(Iterable<String> values) =>
    normalizedMailAddresses(values).toList()..sort();

List<String> _replyRecipients({
  required MailAccountRecord account,
  required MailBodyView source,
  required bool replyAll,
}) {
  final Set<String> self = account.selfAddresses.toSet();
  return _normalizeAddresses(<String>[
    if (source.senderAddress.isNotEmpty) source.senderAddress,
    if (replyAll) ...<String>[...source.recipients, ...source.cc],
  ]).where((String address) => !self.contains(address)).toList();
}

List<Map<String, Object?>> _attachmentFacts(
  List<MailAttachmentInput> attachments,
) => <Map<String, Object?>>[
  for (final MailAttachmentInput attachment in attachments)
    <String, Object?>{
      'filename': attachment.filename,
      'mime': attachment.mime,
      'bytes': attachment.bytes.length,
      'sha256': sha256.convert(attachment.bytes).toString(),
    },
];

List<String> _addresses(
  Map<String, Object?> args,
  String name,
  int min,
  int max,
) {
  if (args[name] == null && min == 0) return const <String>[];
  final List<Object?> raw = ToolArgs.needList(args, name);
  if (raw.length < min || raw.length > max) {
    throw ArgumentErrorLite(
      ToolErrorCodes.badArgument,
      '$name 数量必须在 $min-$max',
    );
  }
  final List<String> out = <String>[];
  for (final Object? item in raw) {
    if (item is! String) {
      throw ArgumentErrorLite(ToolErrorCodes.badArgument, '$name 必须是字符串数组');
    }
    final String address = item.trim();
    if (!_looksLikeAddress(address)) {
      throw ArgumentErrorLite(
        ToolErrorCodes.badArgument,
        '$name 只接受 local@domain，不接受显示名',
      );
    }
    out.add(address);
  }
  return out;
}

bool _looksLikeAddress(String value) {
  if (value.contains('<') || value.contains('>')) return false;
  if (value.contains(' ') || value.contains('\n') || value.contains('\r')) {
    return false;
  }
  final int at = value.indexOf('@');
  if (at <= 0 || at == value.length - 1) return false;
  if (value.indexOf('@', at + 1) >= 0) return false;
  return value.substring(at + 1).contains('.');
}

String _subject(Map<String, Object?> args) {
  final String subject = ToolArgs.needString(args, 'subject');
  if (subject.contains('\n') || subject.contains('\r')) {
    throw const ArgumentErrorLite(ToolErrorCodes.badArgument, 'subject 不能含换行');
  }
  checkMailLength(subject, 'subject', 1, 300);
  return subject;
}

String _body(Map<String, Object?> args) {
  final String body = ToolArgs.needString(args, 'body');
  checkMailLength(body, 'body', 1, 100000);
  return body;
}

/// 单账号每分钟发信上限。
class MailRateLimiter {
  MailRateLimiter({
    this.maxPerMinute = kMailMaxPerMinute,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  final int maxPerMinute;
  final DateTime Function() _clock;
  final Map<String, List<DateTime>> _hits = <String, List<DateTime>>{};

  bool take(String accountId) {
    final DateTime now = _clock();
    final List<DateTime> hits = _hits.putIfAbsent(
      accountId,
      () => <DateTime>[],
    );
    hits.removeWhere(
      (DateTime at) => now.difference(at) > const Duration(minutes: 1),
    );
    if (hits.length >= maxPerMinute) return false;
    hits.add(now);
    return true;
  }

  void reset() => _hits.clear();
}

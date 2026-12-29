/// 邮箱族（8 个工具，契约 06 $6.3.9）。
///
/// ## 一次调用一条连接
///
/// 契约 M5 写明每次调用建连、用完即断（连接 15s、单次 30s），没有 IDLE、
/// 没有后台同步、没有本地索引。本文件按这条写：每个工具进来建连，
/// 干完活 finally 断开。常驻连接会在「用户改了授权码」之后继续用旧凭据，
/// 那种错误最难查。
///
/// ## 读路径只读
///
/// 契约 M1：选文件夹用 EXAMINE，取正文用 BODY.PEEK[]。两者合起来的效果是
/// 「读过一封邮件」在服务器上不留痕迹。列邮件用 ENVELOPE，不取正文（M6），
/// preview 单独用 BODY.PEEK[TEXT]<0.200> 取前 200 字节。
///
/// ## 发信闸只拦新收件人
///
/// 契约 S3：默认不逐封确认。账号自己地址（含别名）与已确认地址直接发；
/// 只有集合外的地址才弹一次卡，确认后入集合。另有 mail.send.confirmEach
/// 这个开关（默认 false），打开后每封都问。
///
/// ## 为什么把发信闸放在工具层而不是服务层
///
/// 服务层（EnoughMailService）只管「连服务器、发出去」；「该不该发」是产品
/// 决策，需要读配置、需要弹 UI。分开放，测试才能只替换传输层而不连网。
library;

import '../../router/tool_api.dart';
import '../../router/tools/tool_support.dart';
import '../local/local_tool.dart';
import 'app_config_tools.dart';
import 'mail_accounts.dart';
import 'mail_arguments.dart';
import 'mail_dispatch_tools.dart';
import 'mail_execution_gate.dart';
import 'mail_execution_ledger.dart';
import 'mail_service.dart';
import 'phone_carrier.dart';
import 'phone_execution_guard.dart';
import 'phone_tool_families.dart';
import 'phone_tool_support.dart';

export 'enough_mail_service.dart';
export 'mail_dispatch_tools.dart' show MailRateLimiter;
export 'mail_service.dart' hide normalizedMailAddresses;

/// 构造邮箱八工具。
List<LocalTool> buildMailTools({
  required MailService service,
  required MailAccountStore accounts,
  required PhoneCarrier carrier,
  MailRecipientGate? gate,
  AppConfigStore? config,
  MailRateLimiter? limiter,
  MailExecutionStore? executionStore,
  MailActionLedger? actionLedger,
  PhoneExecutionGuard? executionGuard,
}) {
  final MailRecipientGate resolvedGate = gate ?? PersistentMailRecipientGate();
  final AppConfigStore resolvedConfig = config ?? PrefsAppConfigStore();
  final MailRateLimiter resolvedLimiter = limiter ?? MailRateLimiter();
  final MailActionLedger resolvedActionLedger =
      actionLedger ??
      MailActionLedger(
        store: executionStore ?? SharedPreferencesMailExecutionStore(),
      );
  final MailExecutionGate executionGate = MailExecutionGate(
    resolvedActionLedger,
  );

  Future<MailAccess> resolve(Map<String, Object?> args) async {
    final String? accountId = ToolArgs.optString(args, 'account');
    final MailAccountRecord? account = accountId == null
        ? await accounts.defaultAccount()
        : await accounts.byId(accountId);
    if (account == null) {
      throw MailToolFailure(
        PhoneToolCodes.mailAccountMissing,
        accountId == null ? '还没有配置邮箱账号，请到设置页添加' : '账号不存在：$accountId',
      );
    }
    final String? password = await accounts.password(account.accountId);
    if (password == null || password.isEmpty) {
      throw const MailToolFailure(
        PhoneToolCodes.mailAccountMissing,
        '这个账号没有存授权码，请到设置页补填',
      );
    }
    return (account: account, password: password);
  }

  Future<bool> confirmEachEnabled() async {
    final Object? raw = await resolvedConfig.read(
      AppConfigKeys.mailSendConfirmEach,
    );
    return raw is bool ? raw : false;
  }

  Future<MailExecutionAuthorization> authorizeSend({
    required MailAccountRecord account,
    required List<String> recipients,
    required String subject,
  }) async {
    final MailGateDecision decision = await resolvedGate.check(
      account: account,
      recipients: recipients,
      subject: subject,
      confirmEach: await confirmEachEnabled(),
    );
    if (!decision.allowed) {
      final String reason = decision.declineReason ?? 'user_declined';
      return MailExecutionAuthorization.denied(
        reason,
        waitedMs: decision.waitedMs,
        retryable:
            decision.state == 'timeout' ||
            reason == 'confirm_ui_unavailable' ||
            reason == 'confirm_timeout',
      );
    }
    if (executionGuard != null && !decision.promptedNow) {
      final PhoneGuardDecision guarded = await executionGuard.checkOutboundSend(
        accountId: account.accountId,
        recipients: recipients,
        subject: subject,
      );
      if (!guarded.allowed) {
        return MailExecutionAuthorization.denied(
          guarded.code ?? 'permission_revoked:user_denied',
          retryable: guarded.retryable,
        );
      }
    }
    return MailExecutionAuthorization.allowed(waitedMs: decision.waitedMs);
  }

  return <LocalTool>[
    PhoneTool(
      spec: ToolSpec(
        name: PhoneToolNames.mailFolders,
        family: PhoneToolFamilies.mail,
        description: '列出邮箱账号的文件夹。folder 参数的值必须来自这里。',
        parameters: toolParams(<String, Map<String, Object?>>{
          'account': param('string', '账号 ID；省略用默认账号'),
        }),
      ),
      handler: (Map<String, Object?> args) async {
        final MailAccess ctx = await resolve(args);
        final List<MailFolderView> folders = await service.folders(
          account: ctx.account,
          password: ctx.password,
        );
        return ToolResult.ok(<String, Object?>{
          'account': ctx.account.accountId,
          'folders': <Map<String, Object?>>[
            for (final MailFolderView folder in folders) folder.toJson(),
          ],
        });
      },
    ),
    PhoneTool(
      spec: ToolSpec(
        name: PhoneToolNames.mailList,
        family: PhoneToolFamilies.mail,
        description: '按 UID 倒序列出一个文件夹里的邮件，不取正文（只有 preview）。',
        parameters: toolParams(<String, Map<String, Object?>>{
          'account': param('string', '账号 ID；省略用默认账号'),
          'folder': param('string', '文件夹 path，须来自 mail_folders，默认 INBOX'),
          'limit': param('integer', '返回条数，1-100，默认 20'),
          'beforeUid': param('string', '上一页返回的 nextBeforeUid'),
          'since': param('string', '只返回此时间之后收到的邮件，ISO8601'),
          'unreadOnly': param('boolean', '只看未读，默认 false'),
        }),
      ),
      handler: (Map<String, Object?> args) async {
        final MailAccess ctx = await resolve(args);
        final MailListPage page = await service.list(
          account: ctx.account,
          password: ctx.password,
          folder: ToolArgs.optString(args, 'folder') ?? 'INBOX',
          limit: _range(args, 'limit', 20, 1, 100),
          beforeUid: ToolArgs.optString(args, 'beforeUid'),
          since: _iso(args, 'since'),
          unreadOnly: ToolArgs.optBool(args, 'unreadOnly', false),
        );
        return ToolResult.ok(page.toJson());
      },
    ),
    PhoneTool(
      spec: ToolSpec(
        name: PhoneToolNames.mailRead,
        family: PhoneToolFamilies.mail,
        description: '读一封邮件的正文与附件清单。只读，不标已读。',
        parameters: toolParams(
          <String, Map<String, Object?>>{
            'mailId': param(
              'string',
              '邮件 ID，前缀 mai_，取自 mail_list / mail_search',
            ),
            'maxChars': param('integer', '正文最多字符数，1-20000，默认 4000'),
            'includeHtml': param('boolean', '是否附原始 HTML（最多 8000 字符），默认 false'),
          },
          required: <String>['mailId'],
        ),
      ),
      handler: (Map<String, Object?> args) async {
        final MailAccess ctx = await resolve(args);
        final MailIdParts id = requireMailId(args, ctx.account);
        final MailBodyView body = await service.read(
          account: ctx.account,
          password: ctx.password,
          id: id,
          maxChars: _range(args, 'maxChars', kMailDefaultChars, 1, 20000),
          includeHtml: ToolArgs.optBool(args, 'includeHtml', false),
        );
        return ToolResult.ok(body.toJson());
      },
    ),
    PhoneTool(
      spec: ToolSpec(
        name: PhoneToolNames.mailSearch,
        family: PhoneToolFamilies.mail,
        description: '在服务器侧做 TEXT 检索（全头加正文）。不建本地索引。',
        parameters: toolParams(
          <String, Map<String, Object?>>{
            'query': param('string', '关键词，1-200 字符'),
            'account': param('string', '账号 ID；省略用默认账号'),
            'folder': param('string', '文件夹 path，默认 INBOX'),
            'sender': param('string', '发件人过滤，最多 120 字符'),
            'since': param('string', '起始时间，ISO8601'),
            'until': param('string', '截止时间，ISO8601'),
            'limit': param('integer', '返回条数，1-100，默认 20'),
          },
          required: <String>['query'],
        ),
      ),
      handler: (Map<String, Object?> args) async {
        final MailAccess ctx = await resolve(args);
        final String query = ToolArgs.needString(args, 'query');
        checkMailLength(query, 'query', 1, 200);
        final String? sender = ToolArgs.optString(args, 'sender');
        if (sender != null) checkMailLength(sender, 'sender', 1, 120);
        final MailListPage page = await service.search(
          account: ctx.account,
          password: ctx.password,
          query: query,
          folder: ToolArgs.optString(args, 'folder') ?? 'INBOX',
          sender: sender,
          since: _iso(args, 'since'),
          until: _iso(args, 'until'),
          limit: _range(args, 'limit', 20, 1, 100),
        );
        return ToolResult.ok(page.toJson());
      },
    ),
    PhoneTool(
      spec: ToolSpec(
        name: PhoneToolNames.mailAttachmentRead,
        family: PhoneToolFamilies.mail,
        description: '读一个附件的正文。只解文本类，二进制回 unsupported_mime。',
        parameters: toolParams(
          <String, Map<String, Object?>>{
            'mailId': param('string', '邮件 ID，前缀 mai_'),
            'partId': param(
              'string',
              '附件分片 ID，取自 mail_read 的 attachments[].partId',
            ),
            'maxChars': param('integer', '最多字符数，1-20000，默认 4000'),
          },
          required: <String>['mailId', 'partId'],
        ),
      ),
      handler: (Map<String, Object?> args) async {
        final MailAccess ctx = await resolve(args);
        final MailIdParts id = requireMailId(args, ctx.account);
        final MailAttachmentBody body = await service.attachment(
          account: ctx.account,
          password: ctx.password,
          id: id,
          partId: ToolArgs.needString(args, 'partId'),
          maxChars: _range(args, 'maxChars', kMailDefaultChars, 1, 20000),
        );
        return ToolResult.ok(body.toJson());
      },
    ),
    ...buildOutboundMailTools(
      service: service,
      resolve: resolve,
      carrier: carrier,
      authorizeSend: authorizeSend,
      limiter: resolvedLimiter,
      executionGate: executionGate,
    ),
  ];
}

int _range(
  Map<String, Object?> args,
  String name,
  int fallback,
  int min,
  int max,
) {
  final int? raw = ToolArgs.optInt(args, name);
  if (raw == null) return fallback;
  if (raw < min || raw > max) {
    throw ArgumentErrorLite(ToolErrorCodes.badArgument, '$name 必须在 $min-$max');
  }
  return raw;
}

String? _iso(Map<String, Object?> args, String name) =>
    ToolArgs.optIso(args, name)?.toUtc().toIso8601String();

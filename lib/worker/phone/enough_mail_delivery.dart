import 'package:enough_mail/enough_mail.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;

import 'enough_mail_mime.dart';
import 'mail_accounts.dart';
import 'mail_execution_gate.dart';
import 'mail_service.dart';
import 'phone_tool_support.dart';

/// 选「已发送」文件夹（D-01）：显式配置 → 会话标志位 → 名称匹配。
///
/// 用户在邮箱账号页填的 `sentFolder` 必须先生效，否则就是一个「界面给了
/// 输入位、值被静默丢掉」的缺陷。三级优先级的顺序与实施计划 §7.2 A1 一致：
///
/// 1. 显式路径非空且与某个 [Mailbox.path] 相等（忽略大小写与首尾空白）；
/// 2. 否则取带 [MailboxFlag.sent] 的会话标志位；
/// 3. 再否则取名称或路径含 `sent` / `已发送` 的。
///
/// 三级都不命中返回 null，由调用方如实报 `sent_folder_missing`。
@visibleForTesting
Mailbox? selectSentMailbox(List<Mailbox> boxes, String? explicitPath) {
  final String? explicit = explicitPath?.trim();
  if (explicit != null && explicit.isNotEmpty) {
    final String wanted = explicit.toLowerCase();
    for (final Mailbox box in boxes) {
      if (box.path.trim().toLowerCase() == wanted) return box;
    }
  }
  for (final Mailbox box in boxes) {
    if (box.hasFlag(MailboxFlag.sent)) return box;
  }
  for (final Mailbox box in boxes) {
    final String name = box.name.toLowerCase();
    final String path = box.path.toLowerCase();
    if (name.contains('sent') ||
        path.contains('sent') ||
        name.contains('已发送') ||
        path.contains('已发送')) {
      return box;
    }
  }
  return null;
}

Future<MailSendOutcome> deliverMail(
  MailClient client,
  ImapClient imap,
  MailAccountRecord account,
  PreparedMail prepared,
) async {
  try {
    await client.sendMessage(
      prepared.message,
      from: mailFromAddress(account),
      appendToSent: false,
    );
  } on SmtpException catch (error) {
    if (_isPermanentSmtpFailure(error)) {
      throw const MailSendRejectedException('smtp_rejected');
    }
    throw MailToolFailure(
      PhoneToolCodes.mailUnreachable,
      error.message ?? 'smtp',
    );
  } on MailException catch (error) {
    if (_isPermanentSmtpFailure(error)) {
      throw const MailSendRejectedException('smtp_rejected');
    }
    rethrow;
  }
  final String acceptedAt = DateTime.now().toUtc().toIso8601String();
  return archiveAcceptedMail(client, imap, account, prepared, acceptedAt);
}

/// 仅补写已发送副本。恢复归档时不得再次调用 SMTP。
Future<MailSendOutcome> archiveAcceptedMail(
  MailClient client,
  ImapClient imap,
  MailAccountRecord account,
  PreparedMail prepared,
  String? acceptedAt,
) async {
  final ({String? failure, bool archived}) archive = await _archiveMessage(
    client,
    imap,
    account,
    prepared.message,
  );
  return MailSendOutcome(
    state: 'sent',
    messageId: prepared.messageId,
    acceptedAt: acceptedAt ?? DateTime.now().toUtc().toIso8601String(),
    archived: archive.archived,
    archiveFailure: archive.failure,
    threadHeadersMissing: prepared.threadHeadersMissing,
  );
}

bool _isPermanentSmtpFailure(Object error) {
  if (error is SmtpException) {
    return error.response.type == SmtpResponseType.fatalError;
  }
  if (error is MailException && error.details is SmtpResponse) {
    return (error.details as SmtpResponse).type == SmtpResponseType.fatalError;
  }
  return false;
}

Future<({String? failure, bool archived})> _archiveMessage(
  MailClient client,
  ImapClient imap,
  MailAccountRecord account,
  MimeMessage message,
) async {
  try {
    final List<Mailbox> boxes =
        client.mailboxes ?? await client.listMailboxes();
    final Mailbox? sent = selectSentMailbox(boxes, account.sentFolder);
    if (sent == null) {
      return (archived: false, failure: 'sent_folder_missing');
    }
    await imap.appendMessage(
      message,
      flags: const <String>[MessageFlags.seen],
      targetMailbox: sent,
    );
    return (archived: true, failure: null);
  } on Object catch (error) {
    return (archived: false, failure: 'append_failed:${error.runtimeType}');
  }
}

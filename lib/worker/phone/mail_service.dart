import 'dart:convert';
import 'dart:typed_data';

import 'mail_accounts.dart';

/// 单封邮件大小上限（S7）：20 MiB。
const int kMailMaxBytes = 20 * 1024 * 1024;

/// 单账号每分钟发信上限（S7）。
const int kMailMaxPerMinute = 10;

/// 单次调用总预算（M5）。
const Duration kMailCallBudget = Duration(seconds: 30);

/// 建连预算（M5）。
const Duration kMailConnectBudget = Duration(seconds: 15);

/// 正文默认截断长度。
const int kMailDefaultChars = 4000;

/// HTML 原文最多附多少字符。
const int kMailMaxHtmlChars = 8000;

/// 引用原文最多多少字符（S5 的 quoteOriginal）。
const int kMailQuoteChars = 8000;

// ---------------------------------------------------------------------------
// mailId 编解码（M2）
// ---------------------------------------------------------------------------

/// mailId 的四段：账号 / uidValidity / uid / 文件夹。
///
/// 契约 M2 要求 mai_ + base64url(`<accountId>|<uidValidity>|<uid>|<folder>`)。
/// 带上 uidValidity 是为了在邮箱重建后能明确说「这个 id 过期了」，
/// 而不是拿旧 uid 去撞一封完全无关的新邮件。
class MailIdParts {
  const MailIdParts({
    required this.accountId,
    required this.uidValidity,
    required this.uid,
    required this.folder,
  });

  final String accountId;
  final int uidValidity;
  final int uid;
  final String folder;

  String encode() {
    final String rawText = '$accountId|$uidValidity|$uid|$folder';
    return 'mai_${base64Url.encode(utf8.encode(rawText)).replaceAll('=', '')}';
  }

  static MailIdParts? tryParse(String mailId) {
    if (!mailId.startsWith('mai_')) return null;
    final String body = mailId.substring(4);
    if (body.isEmpty) return null;
    String padded = body;
    final int remainder = padded.length % 4;
    if (remainder == 2) {
      padded += '==';
    } else if (remainder == 3) {
      padded += '=';
    } else if (remainder == 1) {
      return null;
    }
    final String rawText;
    try {
      rawText = utf8.decode(base64Url.decode(padded));
    } on FormatException {
      return null;
    }
    final List<String> parts = rawText.split('|');
    if (parts.length != 4) return null;
    final int? uidValidity = int.tryParse(parts[1]);
    final int? uid = int.tryParse(parts[2]);
    if (uidValidity == null || uid == null || parts[3].isEmpty) return null;
    if (parts[0].isEmpty) return null;
    return MailIdParts(
      accountId: parts[0],
      uidValidity: uidValidity,
      uid: uid,
      folder: parts[3],
    );
  }
}

// ---------------------------------------------------------------------------
// 传输层的数据形状
// ---------------------------------------------------------------------------

/// 一个文件夹的视图。
class MailFolderView {
  const MailFolderView({
    required this.path,
    required this.displayName,
    required this.delimiter,
    required this.flags,
    required this.unread,
    required this.total,
  });

  final String path;
  final String displayName;
  final String delimiter;
  final List<String> flags;
  final int unread;
  final int total;

  Map<String, Object?> toJson() => <String, Object?>{
    'path': path,
    'displayName': displayName,
    'delimiter': delimiter,
    'flags': flags,
    'unread': unread,
    'total': total,
  };
}

/// 附件元数据（mail_read 只列这些，不取内容）。
class MailAttachmentView {
  const MailAttachmentView({
    required this.partId,
    required this.filename,
    required this.mime,
    required this.sizeBytes,
    required this.textReadable,
  });

  final String partId;
  final String filename;
  final String mime;
  final int sizeBytes;
  final bool textReadable;

  Map<String, Object?> toJson() => <String, Object?>{
    'partId': partId,
    'filename': filename,
    'mime': mime,
    'sizeBytes': sizeBytes,
    'textReadable': textReadable,
  };
}

/// 列表里的一封邮件。
class MailMessageView {
  const MailMessageView({
    required this.mailId,
    required this.account,
    required this.folder,
    required this.uid,
    required this.subject,
    required this.senderName,
    required this.senderAddress,
    required this.recipients,
    required this.receivedAt,
    required this.sizeBytes,
    required this.flags,
    required this.hasAttachments,
    required this.preview,
  });

  final String mailId;
  final String account;
  final String folder;
  final int uid;
  final String subject;
  final String senderName;
  final String senderAddress;
  final List<String> recipients;
  final String receivedAt;
  final int sizeBytes;
  final List<String> flags;
  final bool hasAttachments;
  final String preview;

  Map<String, Object?> toJson() => <String, Object?>{
    'mailId': mailId,
    'account': account,
    'folder': folder,
    'uid': uid,
    'subject': subject,
    'sender': <String, Object?>{'name': senderName, 'address': senderAddress},
    'recipients': recipients,
    'receivedAt': receivedAt,
    'sizeBytes': sizeBytes,
    'flags': flags,
    'hasAttachments': hasAttachments,
    'preview': preview,
  };
}

/// 一页列表。
class MailListPage {
  const MailListPage({required this.messages, this.nextBeforeUid});

  final List<MailMessageView> messages;
  final int? nextBeforeUid;

  Map<String, Object?> toJson() => <String, Object?>{
    'messages': <Map<String, Object?>>[
      for (final MailMessageView m in messages) m.toJson(),
    ],
    if (nextBeforeUid != null) 'nextBeforeUid': '$nextBeforeUid',
  };
}

/// 一封邮件的正文视图。
class MailBodyView {
  const MailBodyView({
    required this.mailId,
    required this.subject,
    required this.senderName,
    required this.senderAddress,
    required this.recipients,
    required this.cc,
    required this.receivedAt,
    required this.body,
    required this.bodyTruncated,
    required this.html,
    required this.attachments,
    required this.messageId,
    required this.references,
  });

  final String mailId;
  final String subject;
  final String senderName;
  final String senderAddress;
  final List<String> recipients;
  final List<String> cc;
  final String receivedAt;
  final String body;
  final bool bodyTruncated;
  final String? html;
  final List<MailAttachmentView> attachments;

  /// 原邮件 Message-ID（回复时做 In-Reply-To，S5）。
  final String? messageId;

  /// 原邮件 References（回复时追加，S5）。
  final String? references;

  Map<String, Object?> toJson() => <String, Object?>{
    'mailId': mailId,
    'subject': subject,
    'sender': <String, Object?>{'name': senderName, 'address': senderAddress},
    'recipients': recipients,
    'cc': cc,
    'receivedAt': receivedAt,
    'body': body,
    'bodyTruncated': bodyTruncated,
    if (html != null) 'html': html,
    'attachments': <Map<String, Object?>>[
      for (final MailAttachmentView a in attachments) a.toJson(),
    ],
  };
}

/// 附件正文视图。
class MailAttachmentBody {
  const MailAttachmentBody({
    required this.partId,
    required this.filename,
    required this.mime,
    required this.text,
    required this.truncated,
  });

  final String partId;
  final String filename;
  final String mime;
  final String text;
  final bool truncated;

  Map<String, Object?> toJson() => <String, Object?>{
    'partId': partId,
    'filename': filename,
    'mime': mime,
    'text': text,
    'truncated': truncated,
  };
}

/// 一个待发附件。
class MailAttachmentInput {
  const MailAttachmentInput({
    required this.filename,
    required this.mime,
    required this.bytes,
  });

  final String filename;
  final String mime;
  final Uint8List bytes;
}

/// 一封待发邮件。
class MailOutgoing {
  const MailOutgoing({
    required this.to,
    required this.cc,
    required this.bcc,
    required this.subject,
    required this.body,
    required this.bodyFormat,
    required this.attachments,
  });

  final List<String> to;
  final List<String> cc;
  final List<String> bcc;
  final String subject;
  final String body;

  /// text 或 html。
  final String bodyFormat;
  final List<MailAttachmentInput> attachments;

  int get totalBytes {
    int total = utf8.encode(body).length;
    for (final MailAttachmentInput a in attachments) {
      total += a.bytes.length;
    }
    return total;
  }
}

/// 已由服务接收的邮件的归档重放载荷。
class MailArchivePayload {
  const MailArchivePayload({
    required this.verb,
    this.outgoing,
    this.originalId,
    this.body = '',
    this.replyAll = false,
    this.quoteOriginal = true,
    this.to = const <String>[],
    this.cc = const <String>[],
    this.includeOriginalAttachments = true,
    this.attachments = const <MailAttachmentInput>[],
  });

  final String verb;
  final MailOutgoing? outgoing;
  final MailIdParts? originalId;
  final String body;
  final bool replyAll;
  final bool quoteOriginal;
  final List<String> to;
  final List<String> cc;
  final bool includeOriginalAttachments;
  final List<MailAttachmentInput> attachments;
}

/// 已接收邮件只补归档的传输能力，不重新投递。
abstract class MailArchiveRecovery {
  Future<MailSendOutcome> archiveOnly({
    required MailAccountRecord account,
    required String password,
    required MailArchivePayload payload,
    required String messageId,
    String? acceptedAt,
  });
}

/// 回复时核对本次读到的收件人与实际构建回复时一致。
abstract class MailRecipientBoundReplyService {
  Future<MailSendOutcome> replyBound({
    required MailAccountRecord account,
    required String password,
    required MailIdParts id,
    required String body,
    required bool replyAll,
    required bool quoteOriginal,
    required List<MailAttachmentInput> attachments,
    required List<String> expectedRecipients,
  });
}

/// 发送结果（契约 $6.3.9 的返回体）。
class MailSendOutcome {
  const MailSendOutcome({
    required this.state,
    this.messageId,
    this.acceptedAt,
    this.archived = false,
    this.declineReason,
    this.waitedMs = 0,
    this.threadHeadersMissing = false,
    this.archiveFailure,
  });

  /// sent / declined / timeout（闭集）。
  final String state;
  final String? messageId;
  final String? acceptedAt;
  final bool archived;
  final String? declineReason;
  final int waitedMs;

  /// S5：原邮件缺 Message-ID 时为真（两条线程头都省略）。
  final bool threadHeadersMissing;

  /// 归档失败原因码（S6：不影响 sent）。
  final String? archiveFailure;

  Map<String, Object?> toJson() => <String, Object?>{
    'state': state,
    if (messageId != null) 'messageId': messageId,
    if (acceptedAt != null) 'acceptedAt': acceptedAt,
    'archived': archived,
    if (declineReason != null) 'declineReason': declineReason,
    'waitedMs': waitedMs,
    if (threadHeadersMissing) 'threadHeadersMissing': true,
    if (archiveFailure != null) 'archiveFailure': archiveFailure,
  };
}

/// 传输层错误：带契约失败码。
class MailToolFailure implements Exception {
  const MailToolFailure(this.code, [this.hint]);

  final String code;
  final String? hint;

  @override
  String toString() => hint == null ? code : '$code:$hint';
}

// ---------------------------------------------------------------------------
// 传输层接口
// ---------------------------------------------------------------------------

/// 邮箱传输层。
///
/// 工具层只认这个接口；EnoughMailService 是生产实现，测试用假实现。
abstract class MailService {
  Future<List<MailFolderView>> folders({
    required MailAccountRecord account,
    required String password,
  });

  Future<MailListPage> list({
    required MailAccountRecord account,
    required String password,
    required String folder,
    required int limit,
    String? beforeUid,
    String? since,
    required bool unreadOnly,
  });

  Future<MailBodyView> read({
    required MailAccountRecord account,
    required String password,
    required MailIdParts id,
    required int maxChars,
    required bool includeHtml,
  });

  Future<MailListPage> search({
    required MailAccountRecord account,
    required String password,
    required String query,
    required String folder,
    String? sender,
    String? since,
    String? until,
    required int limit,
  });

  Future<MailAttachmentBody> attachment({
    required MailAccountRecord account,
    required String password,
    required MailIdParts id,
    required String partId,
    required int maxChars,
  });

  Future<MailSendOutcome> send({
    required MailAccountRecord account,
    required String password,
    required MailOutgoing message,
  });

  Future<MailSendOutcome> reply({
    required MailAccountRecord account,
    required String password,
    required MailIdParts id,
    required String body,
    required bool replyAll,
    required bool quoteOriginal,
    required List<MailAttachmentInput> attachments,
  });

  Future<MailSendOutcome> forward({
    required MailAccountRecord account,
    required String password,
    required MailIdParts id,
    required List<String> to,
    required List<String> cc,
    required String body,
    required bool includeOriginalAttachments,
    required List<MailAttachmentInput> attachments,
  });
}

// ---------------------------------------------------------------------------
// 连接探测端口（M5c-1 W4）
// ---------------------------------------------------------------------------

/// 连接探测端口：只验「能不能登录」，不读信、不发信。
///
/// 设置页的「测试连接」只认这个接口；生产实现是 `EnoughMailProbe`，测试注入
/// 假实现来数调用次数并断言回话，于是「测试连接」不会被误写成一次真发信。
abstract class MailConnectionProbe {
  /// 进项与出项各登录一次。
  ///
  /// 成功正常返回；失败抛 [MailToolFailure]，且稳定码只可能是
  /// `mail_auth_failed` 或 `mail_unreachable` 两个——不存在第三个。
  Future<void> check(MailAccountRecord account, String password);
}

Set<String> normalizedMailAddresses(Iterable<String> values) => <String>{
  for (final String value in values)
    if (value.trim().isNotEmpty) value.trim().toLowerCase(),
};

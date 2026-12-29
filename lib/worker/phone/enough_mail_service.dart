import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:enough_mail/enough_mail.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:uuid/uuid.dart';

import '../../router/tools/tool_support.dart';
import 'mail_accounts.dart';
import 'mail_execution_gate.dart';
import 'mail_service.dart';
import 'phone_tool_support.dart';

class _PreparedDelivery {
  const _PreparedDelivery({
    required this.message,
    required this.messageId,
    this.threadHeadersMissing = false,
  });

  final MimeMessage message;
  final String messageId;
  final bool threadHeadersMissing;
}

/// 把 enough_mail 的原始错误文本折成两个稳定失败码。
///
/// 认证类关键词命中判授权失败，其余一律判不可达并把原文当作 hint（原文只进
/// 日志与 Worker 报告，不进用户可见文案）。抽成顶层函数是为了让
/// [EnoughMailProbe] 与 [EnoughMailService] 共用同一套判定，不产生第二份。
MailToolFailure _classifyMailFailure(String message) {
  final String lower = message.toLowerCase();
  if (lower.contains('auth') ||
      lower.contains('login') ||
      lower.contains('credential') ||
      lower.contains('password')) {
    return MailToolFailure(PhoneToolCodes.mailAuthFailed, '授权码或登录名被拒');
  }
  return MailToolFailure(PhoneToolCodes.mailUnreachable, message);
}

Future<T> _connected<T>(
  MailClient client,
  Future<T> Function() operation, {
  bool probe = false,
}) async {
  try {
    await client.connect(timeout: kMailConnectBudget);
    return await operation();
  } on MailToolFailure {
    rethrow;
  } on TimeoutException {
    throw const MailToolFailure(PhoneToolCodes.mailUnreachable, '服务器在预算内没有应答');
  } on SocketException catch (error) {
    throw MailToolFailure(
      PhoneToolCodes.mailUnreachable,
      error.osError?.message ?? 'socket',
    );
  } on HandshakeException {
    throw const MailToolFailure(PhoneToolCodes.mailUnreachable, 'TLS 握手失败');
  } on MailException catch (error) {
    throw _classifyMailFailure(error.message ?? '');
  } on SmtpException catch (error) {
    if (!probe) rethrow;
    throw _classifyMailFailure(error.message ?? '');
  } on ImapException catch (error) {
    throw _classifyMailFailure(error.message ?? '');
  } finally {
    try {
      await client.disconnect();
    } on Object {
      // 断开失败不影响本次结果。
    }
  }
}

// ---------------------------------------------------------------------------
// 生产实现：enough_mail
// ---------------------------------------------------------------------------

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

/// enough_mail 3.0.0 的实现。
///
/// 每个方法一次建连、一次断开（M5）。TLS 定死在 MailAccountRecord.toMailAccount，
/// 这里不碰 SocketType，也就不存在「某处忘了强制 TLS」的漏洞。
class EnoughMailService
    implements
        MailService,
        MailArchiveRecovery,
        MailRecipientBoundReplyService {
  const EnoughMailService();

  @override
  Future<List<MailFolderView>> folders({
    required MailAccountRecord account,
    required String password,
  }) {
    return _withClient(account, password, (
      MailClient client,
      ImapClient imap,
    ) async {
      final List<Mailbox> boxes =
          client.mailboxes ?? await client.listMailboxes();
      final List<MailFolderView> out = <MailFolderView>[];
      for (final Mailbox box in boxes) {
        int unread = box.messagesUnseen;
        int total = box.messagesExists;
        try {
          final Mailbox status = await imap.statusMailbox(box, <StatusFlags>[
            StatusFlags.messages,
            StatusFlags.unseen,
            StatusFlags.uidValidity,
          ]);
          unread = status.messagesUnseen;
          total = status.messagesExists;
        } on Object {
          // STATUS 不被支持的服务器：退回 listMailboxes 给的数字。
        }
        out.add(
          MailFolderView(
            path: box.path,
            displayName: box.name,
            delimiter: box.pathSeparator,
            flags: <String>[
              for (final MailboxFlag flag in box.flags) _flagName(flag),
            ],
            unread: unread,
            total: total,
          ),
        );
      }
      return out;
    });
  }

  @override
  Future<MailListPage> list({
    required MailAccountRecord account,
    required String password,
    required String folder,
    required int limit,
    String? beforeUid,
    String? since,
    required bool unreadOnly,
  }) {
    return _queryPage(
      account: account,
      password: password,
      folder: folder,
      limit: limit,
      before: _parseBeforeUid(beforeUid),
      query: () => SearchQueryBuilder.from(
        '',
        SearchQueryType.allTextHeaders,
        messageType: unreadOnly
            ? SearchMessageType.unseen
            : SearchMessageType.all,
        since: since == null ? null : DateTime.tryParse(since),
      ),
    );
  }

  @override
  Future<MailBodyView> read({
    required MailAccountRecord account,
    required String password,
    required MailIdParts id,
    required int maxChars,
    required bool includeHtml,
  }) {
    return _withClient(account, password, (
      MailClient client,
      ImapClient imap,
    ) async {
      final MimeMessage message = await _fetchFull(imap, id, client);
      return _bodyOf(message, id, maxChars: maxChars, includeHtml: includeHtml);
    });
  }

  @override
  Future<MailListPage> search({
    required MailAccountRecord account,
    required String password,
    required String query,
    required String folder,
    String? sender,
    String? since,
    String? until,
    required int limit,
  }) {
    return _queryPage(
      account: account,
      password: password,
      folder: folder,
      limit: limit,
      query: () {
        final SearchQueryBuilder builder = SearchQueryBuilder.from(
          query,
          SearchQueryType.allTextHeaders,
          since: since == null ? null : DateTime.tryParse(since),
          before: until == null ? null : DateTime.tryParse(until),
        );
        if (sender != null && sender.isNotEmpty) {
          builder.add(SearchTermFrom(sender));
        }
        return builder;
      },
    );
  }

  Future<MailListPage> _queryPage({
    required MailAccountRecord account,
    required String password,
    required String folder,
    required int limit,
    required SearchQueryBuilder Function() query,
    int? before,
  }) {
    return _withClient(account, password, (
      MailClient client,
      ImapClient imap,
    ) async {
      final Mailbox box = await _examine(client, imap, folder);
      final int uidValidity = box.uidValidity ?? 0;
      return _fetchPage(
        imap: imap,
        account: account,
        folder: folder,
        uidValidity: uidValidity,
        uids: await _uids(imap, query()),
        limit: limit,
        before: before,
      );
    });
  }

  @override
  Future<MailAttachmentBody> attachment({
    required MailAccountRecord account,
    required String password,
    required MailIdParts id,
    required String partId,
    required int maxChars,
  }) {
    return _withClient(account, password, (
      MailClient client,
      ImapClient imap,
    ) async {
      final MimeMessage message = await _fetchFull(imap, id, client);
      final List<ContentInfo> infos = <ContentInfo>[];
      message.collectContentInfo(ContentDisposition.attachment, infos, null);
      ContentInfo? target;
      for (final ContentInfo info in infos) {
        if (info.fetchId == partId) {
          target = info;
          break;
        }
      }
      if (target == null) {
        throw const MailToolFailure(
          PhoneToolCodes.mailNotFound,
          'partId 不在该邮件的附件清单里',
        );
      }
      final MediaType? media = target.mediaType;
      if (!_textReadable(media)) {
        throw MailToolFailure(
          PhoneToolCodes.unsupportedMime,
          '这份 ${media?.text ?? 'application/octet-stream'} 需要发给远程 Worker 处理',
        );
      }
      final MimePart? part = message.getPart(partId);
      if (part == null) {
        throw const MailToolFailure(PhoneToolCodes.mailNotFound, '附件分片不存在');
      }
      final String text = part.decodeContentText() ?? '';
      final bool truncated = text.length > maxChars;
      return MailAttachmentBody(
        partId: partId,
        filename: target.fileName ?? '',
        mime: media?.text ?? 'application/octet-stream',
        text: truncated ? text.substring(0, maxChars) : text,
        truncated: truncated,
      );
    });
  }

  @override
  Future<MailSendOutcome> send({
    required MailAccountRecord account,
    required String password,
    required MailOutgoing message,
  }) => _withClient(
    account,
    password,
    (MailClient client, ImapClient imap) async =>
        _deliver(client, imap, account, _prepareSend(account, message)),
  );

  @override
  Future<MailSendOutcome> reply({
    required MailAccountRecord account,
    required String password,
    required MailIdParts id,
    required String body,
    required bool replyAll,
    required bool quoteOriginal,
    required List<MailAttachmentInput> attachments,
  }) => _reply(
    account: account,
    password: password,
    id: id,
    body: body,
    replyAll: replyAll,
    quoteOriginal: quoteOriginal,
    attachments: attachments,
  );

  @override
  Future<MailSendOutcome> replyBound({
    required MailAccountRecord account,
    required String password,
    required MailIdParts id,
    required String body,
    required bool replyAll,
    required bool quoteOriginal,
    required List<MailAttachmentInput> attachments,
    required List<String> expectedRecipients,
  }) => _reply(
    account: account,
    password: password,
    id: id,
    body: body,
    replyAll: replyAll,
    quoteOriginal: quoteOriginal,
    attachments: attachments,
    expectedRecipients: expectedRecipients,
  );

  Future<MailSendOutcome> _reply({
    required MailAccountRecord account,
    required String password,
    required MailIdParts id,
    required String body,
    required bool replyAll,
    required bool quoteOriginal,
    required List<MailAttachmentInput> attachments,
    List<String>? expectedRecipients,
  }) => _withClient(account, password, (
    MailClient client,
    ImapClient imap,
  ) async {
    final MailArchivePayload payload = MailArchivePayload(
      verb: 'reply',
      originalId: id,
      body: body,
      replyAll: replyAll,
      quoteOriginal: quoteOriginal,
      attachments: attachments,
    );
    final _PreparedDelivery prepared = await _prepareReply(
      client,
      imap,
      account,
      payload,
      expectedRecipients: expectedRecipients,
    );
    return _deliver(client, imap, account, prepared);
  });

  @override
  Future<MailSendOutcome> forward({
    required MailAccountRecord account,
    required String password,
    required MailIdParts id,
    required List<String> to,
    required List<String> cc,
    required String body,
    required bool includeOriginalAttachments,
    required List<MailAttachmentInput> attachments,
  }) => _withClient(account, password, (
    MailClient client,
    ImapClient imap,
  ) async {
    final MailArchivePayload payload = MailArchivePayload(
      verb: 'forward',
      originalId: id,
      body: body,
      to: to,
      cc: cc,
      includeOriginalAttachments: includeOriginalAttachments,
      attachments: attachments,
    );
    final _PreparedDelivery prepared = await _prepareForward(
      client,
      imap,
      account,
      payload,
    );
    return _deliver(client, imap, account, prepared);
  });

  @override
  Future<MailSendOutcome> archiveOnly({
    required MailAccountRecord account,
    required String password,
    required MailArchivePayload payload,
    required String messageId,
    String? acceptedAt,
  }) => _withClient(account, password, (
    MailClient client,
    ImapClient imap,
  ) async {
    final _PreparedDelivery prepared = switch (payload.verb) {
      'reply' => await _prepareReply(
        client,
        imap,
        account,
        payload,
        messageId: messageId,
      ),
      'forward' => await _prepareForward(
        client,
        imap,
        account,
        payload,
        messageId: messageId,
      ),
      _ => _prepareSend(account, payload.outgoing!, messageId: messageId),
    };
    final ({String? failure, bool archived}) archive = await _archiveMessage(
      client,
      imap,
      account,
      prepared.message,
    );
    return MailSendOutcome(
      state: 'sent',
      messageId: messageId,
      acceptedAt: acceptedAt ?? DateTime.now().toUtc().toIso8601String(),
      archived: archive.archived,
      archiveFailure: archive.failure,
      threadHeadersMissing: prepared.threadHeadersMissing,
    );
  });

  // -- 内部 ----------------------------------------------------------------

  Future<T> _withClient<T>(
    MailAccountRecord account,
    String password,
    Future<T> Function(MailClient client, ImapClient imap) body,
  ) async {
    final MailClient client = MailClient(account.toMailAccount(password));
    return _connected(client, () {
      final ImapClient imap = client.lowLevelIncomingMailClient as ImapClient;
      return body(client, imap).timeout(kMailCallBudget);
    });
  }

  Future<Mailbox> _examine(
    MailClient client,
    ImapClient imap,
    String folder,
  ) async {
    final List<Mailbox> boxes =
        client.mailboxes ?? await client.listMailboxes();
    for (final Mailbox box in boxes) {
      if (box.path == folder) {
        return imap.examineMailbox(box);
      }
    }
    throw MailToolFailure(
      PhoneToolCodes.mailNotFound,
      'folder 须来自 mail_folders：$folder',
    );
  }

  Future<List<int>> _uids(ImapClient imap, SearchQueryBuilder query) async {
    final SearchImapResult result = await imap.uidSearchMessagesWithQuery(
      query,
    );
    final MessageSequence? seq = result.matchingSequence;
    if (seq == null) return const <int>[];
    return seq.toList()..sort();
  }

  Future<MailListPage> _fetchPage({
    required ImapClient imap,
    required MailAccountRecord account,
    required String folder,
    required int uidValidity,
    required List<int> uids,
    required int limit,
    int? before,
  }) async {
    final List<int> candidates = <int>[
      for (final int uid in uids)
        if (before == null || uid < before) uid,
    ];
    if (candidates.isEmpty) {
      return const MailListPage(messages: <MailMessageView>[]);
    }
    final List<int> page = candidates.reversed.take(limit).toList();
    final MessageSequence sequence = MessageSequence.fromIds(page, isUid: true);
    FetchImapResult fetched;
    try {
      fetched = await imap.uidFetchMessages(
        sequence,
        '(UID FLAGS RFC822.SIZE ENVELOPE BODY.PEEK[TEXT]<0.200>)',
      );
    } on Object {
      // 部分区间取正文不被支持时退回只取信封，preview 留空。
      fetched = await imap.uidFetchMessages(
        sequence,
        '(UID FLAGS RFC822.SIZE ENVELOPE)',
      );
    }
    final Map<int, MimeMessage> byUid = <int, MimeMessage>{
      for (final MimeMessage message in fetched.messages)
        if (message.uid != null) message.uid!: message,
    };
    final List<MailMessageView> views = <MailMessageView>[];
    for (final int uid in page) {
      final MimeMessage? message = byUid[uid];
      if (message == null) continue;
      views.add(
        MailMessageView(
          mailId: MailIdParts(
            accountId: account.accountId,
            uidValidity: uidValidity,
            uid: uid,
            folder: folder,
          ).encode(),
          account: account.accountId,
          folder: folder,
          uid: uid,
          subject: message.decodeSubject() ?? '',
          senderName: _senderOf(message)?.personalName ?? '',
          senderAddress: _senderOf(message)?.email ?? '',
          recipients: <String>[
            for (final MailAddress a in message.to ?? const <MailAddress>[])
              a.email,
          ],
          receivedAt: _dateOf(message),
          sizeBytes: message.size ?? 0,
          flags: <String>[...?message.flags],
          hasAttachments: _hasAttachments(message),
          preview: _previewOf(message),
        ),
      );
    }
    final int? next = page.isEmpty ? null : page.last;
    return MailListPage(
      messages: views,
      nextBeforeUid: next != null && candidates.length > page.length
          ? next
          : null,
    );
  }

  Future<MimeMessage> _fetchFull(
    ImapClient imap,
    MailIdParts id,
    MailClient client,
  ) async {
    final List<Mailbox> boxes =
        client.mailboxes ?? await client.listMailboxes();
    Mailbox? box;
    for (final Mailbox candidate in boxes) {
      if (candidate.path == id.folder) {
        box = candidate;
        break;
      }
    }
    if (box == null) {
      throw MailToolFailure(
        PhoneToolCodes.mailNotFound,
        'folder 已不存在：${id.folder}',
      );
    }
    final Mailbox examined = await imap.examineMailbox(box);
    if (examined.uidValidity != null &&
        id.uidValidity != 0 &&
        examined.uidValidity != id.uidValidity) {
      throw const MailToolFailure(PhoneToolCodes.mailNotFound, '邮箱已重建，请重新列一次');
    }
    final FetchImapResult fetched = await imap.uidFetchMessages(
      MessageSequence.fromId(id.uid, isUid: true),
      '(UID FLAGS RFC822.SIZE BODY.PEEK[])',
    );
    if (fetched.messages.isEmpty) {
      throw const MailToolFailure(PhoneToolCodes.mailNotFound, '该邮件已不存在');
    }
    return fetched.messages.first;
  }

  MailBodyView _bodyOf(
    MimeMessage message,
    MailIdParts id, {
    required int maxChars,
    required bool includeHtml,
  }) {
    String body = message.decodeTextPlainPart() ?? '';
    if (body.trim().isEmpty) {
      body = message.decodeContentText() ?? '';
    }
    final bool truncated = body.length > maxChars;
    String? html;
    if (includeHtml) {
      final String? raw = message.decodeTextHtmlPart();
      if (raw != null && raw.isNotEmpty) {
        html = raw.length > kMailMaxHtmlChars
            ? raw.substring(0, kMailMaxHtmlChars)
            : raw;
      }
    }
    final List<ContentInfo> infos = <ContentInfo>[];
    message.collectContentInfo(ContentDisposition.attachment, infos, null);
    return MailBodyView(
      mailId: id.encode(),
      subject: message.decodeSubject() ?? '',
      senderName: _senderOf(message)?.personalName ?? '',
      senderAddress: _senderOf(message)?.email ?? '',
      recipients: <String>[
        for (final MailAddress a in message.to ?? const <MailAddress>[])
          a.email,
      ],
      cc: <String>[
        for (final MailAddress a in message.cc ?? const <MailAddress>[])
          a.email,
      ],
      receivedAt: _dateOf(message),
      body: truncated ? body.substring(0, maxChars) : body,
      bodyTruncated: truncated,
      html: html,
      attachments: <MailAttachmentView>[
        for (final ContentInfo info in infos)
          MailAttachmentView(
            partId: info.fetchId,
            filename: info.fileName ?? '',
            mime: info.mediaType?.text ?? 'application/octet-stream',
            sizeBytes: info.size ?? 0,
            textReadable: _textReadable(info.mediaType),
          ),
      ],
      messageId:
          message.envelope?.messageId ??
          message.getHeaderValue('message-id') ??
          '',
      references: message.getHeaderValue('references'),
    );
  }

  _PreparedDelivery _prepareSend(
    MailAccountRecord account,
    MailOutgoing message, {
    String? messageId,
  }) {
    final MessageBuilder builder = MessageBuilder();
    builder.subject = message.subject;
    builder.to = <MailAddress>[
      for (final String address in message.to) MailAddress(null, address),
    ];
    if (message.cc.isNotEmpty) {
      builder.cc = <MailAddress>[
        for (final String address in message.cc) MailAddress(null, address),
      ];
    }
    if (message.bcc.isNotEmpty) {
      builder.bcc = <MailAddress>[
        for (final String address in message.bcc) MailAddress(null, address),
      ];
    }
    _fillBody(builder, message.body, message.bodyFormat);
    _fillAttachments(builder, message.attachments);
    return _finishPrepared(account, builder, messageId: messageId);
  }

  Future<_PreparedDelivery> _prepareReply(
    MailClient client,
    ImapClient imap,
    MailAccountRecord account,
    MailArchivePayload payload, {
    String? messageId,
    List<String>? expectedRecipients,
  }) async {
    final MimeMessage original = await _fetchFull(
      imap,
      payload.originalId!,
      client,
    );
    final String originalId =
        original.envelope?.messageId ??
        original.getHeaderValue('message-id') ??
        '';
    final String? originalRefs = original.getHeaderValue('references');
    final Set<String> seen = account.selfAddresses.toSet();
    final List<String> to = <String>[];
    final MailAddress? from = original.from == null || original.from!.isEmpty
        ? null
        : original.from!.first;
    if (from != null && from.email.isNotEmpty) {
      to.add(from.email);
      seen.add(from.email.toLowerCase());
    }
    if (to.isEmpty) {
      throw const MailToolFailure(PhoneToolCodes.mailNotFound, '原邮件没有可回复的发件人');
    }
    final List<String> cc = <String>[];
    if (payload.replyAll) {
      for (final MailAddress address in <MailAddress>[
        ...?original.to,
        ...?original.cc,
      ]) {
        final String key = address.email.toLowerCase();
        if (key.isEmpty || seen.contains(key)) continue;
        seen.add(key);
        cc.add(address.email);
      }
    }
    if (expectedRecipients != null &&
        !_sameRecipients(expectedRecipients, <String>[...to, ...cc])) {
      throw const MailSendRejectedException('reply_recipients_changed');
    }
    final MessageBuilder builder = MessageBuilder();
    final String subject = original.decodeSubject() ?? '';
    builder.subject = subject.toLowerCase().startsWith('re:')
        ? subject
        : 'Re: $subject';
    builder.to = <MailAddress>[
      for (final String address in to) MailAddress(null, address),
    ];
    if (cc.isNotEmpty) {
      builder.cc = <MailAddress>[
        for (final String address in cc) MailAddress(null, address),
      ];
    }
    String text = payload.body;
    if (payload.quoteOriginal) {
      final String quoted = _quote(original);
      if (quoted.isNotEmpty) text = '${payload.body}\n\n$quoted';
    }
    _fillBody(builder, text, 'text');
    _fillAttachments(builder, payload.attachments);
    if (originalId.isNotEmpty) {
      builder.setHeader('In-Reply-To', originalId);
      builder.setHeader(
        'References',
        originalRefs == null || originalRefs.isEmpty
            ? originalId
            : '$originalRefs $originalId',
      );
    }
    return _finishPrepared(
      account,
      builder,
      messageId: messageId,
      threadHeadersMissing: originalId.isEmpty,
    );
  }

  Future<_PreparedDelivery> _prepareForward(
    MailClient client,
    ImapClient imap,
    MailAccountRecord account,
    MailArchivePayload payload, {
    String? messageId,
  }) async {
    final MimeMessage original = await _fetchFull(
      imap,
      payload.originalId!,
      client,
    );
    final MessageBuilder builder = MessageBuilder();
    final String subject = original.decodeSubject() ?? '';
    builder.subject = subject.toLowerCase().startsWith('fwd:')
        ? subject
        : 'Fwd: $subject';
    builder.to = <MailAddress>[
      for (final String address in payload.to) MailAddress(null, address),
    ];
    if (payload.cc.isNotEmpty) {
      builder.cc = <MailAddress>[
        for (final String address in payload.cc) MailAddress(null, address),
      ];
    }
    final String quoted = _quote(original);
    final String text = payload.body.isEmpty
        ? quoted
        : '${payload.body}\n\n$quoted';
    _fillBody(builder, text, 'text');
    final List<MailAttachmentInput> all = <MailAttachmentInput>[
      ...payload.attachments,
    ];
    if (payload.includeOriginalAttachments) {
      final List<ContentInfo> infos = <ContentInfo>[];
      original.collectContentInfo(ContentDisposition.attachment, infos, null);
      for (final ContentInfo info in infos) {
        final MimePart? part = original.getPart(info.fetchId);
        final Uint8List? bytes = part?.decodeContentBinary();
        if (bytes == null) continue;
        all.add(
          MailAttachmentInput(
            filename: info.fileName ?? 'attachment',
            mime: info.mediaType?.text ?? 'application/octet-stream',
            bytes: bytes,
          ),
        );
      }
    }
    _fillAttachments(builder, all);
    return _finishPrepared(account, builder, messageId: messageId);
  }

  _PreparedDelivery _finishPrepared(
    MailAccountRecord account,
    MessageBuilder builder, {
    String? messageId,
    bool threadHeadersMissing = false,
  }) {
    final MimeMessage message = builder.buildMimeMessage();
    final String resolvedId =
        messageId ?? '<${const Uuid().v4()}@${_domainOf(account.email)}>';
    message.setHeader('Message-ID', resolvedId);
    message.from = <MailAddress>[_addressOf(account)];
    return _PreparedDelivery(
      message: message,
      messageId: resolvedId,
      threadHeadersMissing: threadHeadersMissing,
    );
  }

  bool _sameRecipients(List<String> left, List<String> right) {
    final Set<String> first = normalizedMailAddresses(left);
    final Set<String> second = normalizedMailAddresses(right);
    return first.length == second.length && first.containsAll(second);
  }

  Future<MailSendOutcome> _deliver(
    MailClient client,
    ImapClient imap,
    MailAccountRecord account,
    _PreparedDelivery prepared,
  ) async {
    try {
      await client.sendMessage(
        prepared.message,
        from: _addressOf(account),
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
    final ({String? failure, bool archived}) archive = await _archiveMessage(
      client,
      imap,
      account,
      prepared.message,
    );
    return MailSendOutcome(
      state: 'sent',
      messageId: prepared.messageId,
      acceptedAt: acceptedAt,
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
      return (error.details as SmtpResponse).type ==
          SmtpResponseType.fatalError;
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

  void _fillBody(MessageBuilder builder, String body, String format) {
    if (format == 'html') {
      builder.addTextHtml(body);
    } else {
      builder.addTextPlain(body);
    }
  }

  void _fillAttachments(
    MessageBuilder builder,
    List<MailAttachmentInput> items,
  ) {
    for (final MailAttachmentInput item in items) {
      builder.addBinary(
        item.bytes,
        MediaType.guessFromFileName(item.filename),
        filename: item.filename,
      );
    }
  }

  String _quote(MimeMessage original) {
    String body = original.decodeTextPlainPart() ?? '';
    if (body.trim().isEmpty) body = original.decodeContentText() ?? '';
    if (body.isEmpty) return '';
    final String clipped = body.length > kMailQuoteChars
        ? body.substring(0, kMailQuoteChars)
        : body;
    final StringBuffer buffer = StringBuffer();
    buffer.writeln('-------- 原邮件 --------');
    buffer.writeln('From: ${_senderOf(original)?.email ?? ''}');
    buffer.writeln('Date: ${_dateOf(original)}');
    buffer.writeln('Subject: ${original.decodeSubject() ?? ''}');
    buffer.writeln();
    for (final String line in clipped.split('\n')) {
      buffer.writeln('> $line');
    }
    return buffer.toString().trimRight();
  }

  MailAddress _addressOf(MailAccountRecord account) => MailAddress(
    account.displayName.isEmpty ? null : account.displayName,
    account.email,
  );

  MailAddress? _senderOf(MimeMessage message) {
    final List<MailAddress>? from = message.from;
    if (from != null && from.isNotEmpty) return from.first;
    return message.sender;
  }

  String _dateOf(MimeMessage message) {
    final DateTime? date = message.decodeDate();
    if (date != null) return date.toUtc().toIso8601String();
    final String? internal = message.internalDate;
    if (internal != null && internal.isNotEmpty) return internal;
    return '';
  }

  bool _hasAttachments(MimeMessage message) {
    final List<ContentInfo> infos = <ContentInfo>[];
    message.collectContentInfo(ContentDisposition.attachment, infos, null);
    return infos.isNotEmpty;
  }

  String _previewOf(MimeMessage message) {
    final String text = message.decodeContentText() ?? '';
    if (text.isEmpty) return '';
    final StringBuffer buffer = StringBuffer();
    for (final String line in text.split(RegExp(r'\r?\n'))) {
      final String trimmed = line.trim();
      if (trimmed.isEmpty) continue;
      if (trimmed.startsWith('--')) continue;
      if (RegExp(r'^[A-Za-z][A-Za-z0-9-]*:').hasMatch(trimmed)) continue;
      buffer.write(trimmed);
      buffer.write(' ');
      if (buffer.length >= 200) break;
    }
    final String joined = buffer.toString().trim();
    return joined.length > 200 ? joined.substring(0, 200) : joined;
  }

  static bool _textReadable(MediaType? media) {
    if (media == null) return false;
    if (media.isText) return true;
    // `MediaSubtype` 是枚举，没有 `text` 字段；整串 mime 在 `MediaType.text`。
    final String text = media.text.toLowerCase();
    return text == 'application/json' ||
        text == 'application/xml' ||
        text == 'application/csv' ||
        text == 'text/csv';
  }

  static String _domainOf(String email) {
    final int at = email.indexOf('@');
    return at < 0 ? 'localhost' : email.substring(at + 1);
  }

  static int? _parseBeforeUid(String? raw) {
    if (raw == null || raw.isEmpty) return null;
    final int? value = int.tryParse(raw);
    if (value == null) {
      throw const MailToolFailure(
        ToolErrorCodes.badArgument,
        'beforeUid 必须是上一页返回的值',
      );
    }
    return value;
  }

  static String _flagName(MailboxFlag flag) {
    switch (flag) {
      case MailboxFlag.marked:
        return r'\Marked';
      case MailboxFlag.unMarked:
        return r'\Unmarked';
      case MailboxFlag.hasChildren:
        return r'\HasChildren';
      case MailboxFlag.hasNoChildren:
        return r'\HasNoChildren';
      case MailboxFlag.noSelect:
        return r'\Noselect';
      case MailboxFlag.select:
        return r'\Select';
      case MailboxFlag.noInferior:
        return r'\NoInferior';
      case MailboxFlag.subscribed:
        return r'\Subscribed';
      case MailboxFlag.remote:
        return r'\Remote';
      case MailboxFlag.nonExistent:
        return r'\NonExistent';
      case MailboxFlag.all:
        return r'\All';
      case MailboxFlag.inbox:
        return r'\Inbox';
      case MailboxFlag.sent:
        return r'\Sent';
      case MailboxFlag.drafts:
        return r'\Drafts';
      case MailboxFlag.junk:
        return r'\Junk';
      case MailboxFlag.trash:
        return r'\Trash';
      case MailboxFlag.archive:
        return r'\Archive';
      case MailboxFlag.flagged:
        return r'\Flagged';
      case MailboxFlag.virtual:
        return r'\Virtual';
    }
  }
}

/// enough_mail 的生产探测实现。
///
/// 只做三件事：IMAP 登录一次、SMTP 登录一次、断开。不 list 信箱、不取信件、
/// 不发信——否则「测试连接」会给用户制造一次真实投递。
class EnoughMailProbe implements MailConnectionProbe {
  const EnoughMailProbe({
    MailClient Function(MailAccount account)? clientFactory,
  }) : this._(clientFactory);

  const EnoughMailProbe._(this._clientFactory);

  /// 注入缝：默认按 [MailAccount] 新建真实客户端；测试传假客户端来数建连次数。
  final MailClient Function(MailAccount account)? _clientFactory;

  @override
  Future<void> check(MailAccountRecord account, String password) async {
    final MailAccount mailAccount = account.toMailAccount(password);
    final MailClient client =
        _clientFactory?.call(mailAccount) ?? MailClient(mailAccount);
    await _connected<void>(client, () async {
      final SmtpClient smtp = client.lowLevelOutgoingMailClient as SmtpClient;
      await smtp.connectToServer(
        account.outgoingHost,
        account.outgoingPort,
        isSecure: account.outgoingSecurity != 'starttls',
        timeout: kMailConnectBudget,
      );
      await smtp.ehlo().timeout(kMailConnectBudget);
      if (account.outgoingSecurity == 'starttls') {
        await smtp.startTls().timeout(kMailConnectBudget);
      }
      await smtp
          .authenticate(
            account.userName.isEmpty ? account.email : account.userName,
            password,
            _authMechanismOf(smtp),
          )
          .timeout(kMailConnectBudget);
    }, probe: true);
  }

  /// 服务器声明 LOGIN 而没声明 PLAIN 时用 LOGIN，其余按 PLAIN 试一次。
  AuthMechanism _authMechanismOf(SmtpClient smtp) {
    final List<AuthMechanism> offered = smtp.serverInfo.authMechanisms;
    if (offered.contains(AuthMechanism.login) &&
        !offered.contains(AuthMechanism.plain)) {
      return AuthMechanism.login;
    }
    return AuthMechanism.plain;
  }
}

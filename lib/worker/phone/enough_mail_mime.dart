import 'dart:typed_data';

import 'package:enough_mail/enough_mail.dart';
import 'package:uuid/uuid.dart';

import 'mail_accounts.dart';
import 'mail_execution_gate.dart';
import 'mail_service.dart';
import 'phone_tool_support.dart';

class PreparedMail {
  const PreparedMail({
    required this.message,
    required this.messageId,
    this.threadHeadersMissing = false,
  });

  final MimeMessage message;
  final String messageId;
  final bool threadHeadersMissing;
}

PreparedMail prepareSend(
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

PreparedMail prepareReply(
  MimeMessage original,
  MailAccountRecord account,
  MailArchivePayload payload, {
  String? messageId,
  List<String>? expectedRecipients,
}) {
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

PreparedMail prepareForward(
  MimeMessage original,
  MailAccountRecord account,
  MailArchivePayload payload, {
  String? messageId,
}) {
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

PreparedMail _finishPrepared(
  MailAccountRecord account,
  MessageBuilder builder, {
  String? messageId,
  bool threadHeadersMissing = false,
}) {
  final MimeMessage message = builder.buildMimeMessage();
  final String resolvedId =
      messageId ?? '<${const Uuid().v4()}@${_domainOf(account.email)}>';
  message.setHeader('Message-ID', resolvedId);
  message.from = <MailAddress>[mailFromAddress(account)];
  return PreparedMail(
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

void _fillBody(MessageBuilder builder, String body, String format) {
  if (format == 'html') {
    builder.addTextHtml(body);
  } else {
    builder.addTextPlain(body);
  }
}

void _fillAttachments(MessageBuilder builder, List<MailAttachmentInput> items) {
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
  buffer.writeln('From: ${mailSender(original)?.email ?? ''}');
  buffer.writeln('Date: ${mailDate(original)}');
  buffer.writeln('Subject: ${original.decodeSubject() ?? ''}');
  buffer.writeln();
  for (final String line in clipped.split('\n')) {
    buffer.writeln('> $line');
  }
  return buffer.toString().trimRight();
}

MailAddress mailFromAddress(MailAccountRecord account) => MailAddress(
  account.displayName.isEmpty ? null : account.displayName,
  account.email,
);

MailAddress? mailSender(MimeMessage message) {
  final List<MailAddress>? from = message.from;
  if (from != null && from.isNotEmpty) return from.first;
  return message.sender;
}

String mailDate(MimeMessage message) {
  final DateTime? date = message.decodeDate();
  if (date != null) return date.toUtc().toIso8601String();
  final String? internal = message.internalDate;
  if (internal != null && internal.isNotEmpty) return internal;
  return '';
}

String _domainOf(String email) {
  final int at = email.indexOf('@');
  return at < 0 ? 'localhost' : email.substring(at + 1);
}

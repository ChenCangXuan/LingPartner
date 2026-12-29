/// 心智对象的内容指纹：用于召回去重时区分「同 ID 旧内容」与「已修订内容」。
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';

import 'memory_document.dart';

/// 由 revision 与可见内容共同算出的稳定指纹。
///
/// revision 变化或正文/摘要/时间任一变化都会得到不同指纹；同一文件重复读取
/// 逐字节稳定。
String memoryDocumentFingerprint(MemoryDocument doc) {
  final String payload = <String>[
    doc.id ?? '',
    doc.revision?.toString() ?? '',
    doc.summary ?? '',
    doc.updatedAt ?? '',
    doc.occurredAt ?? '',
    doc.body,
  ].join('\n');
  return sha256.convert(utf8.encode(payload)).toString();
}

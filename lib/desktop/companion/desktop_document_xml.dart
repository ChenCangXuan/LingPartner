part of 'desktop_documents.dart';

// 只读取 SpreadsheetML 需要的元素、属性和文本。按顺序消费，
// 不建整棵文档树，不处理 DTD、外部实体或自定义实体。
const _badXml = FormatException('XLSX 内部 XML 无效或不完整，请重新导出工作簿。');
final _tagName = RegExp(r'<(/?)([a-zA-Z_][\w.:-]{0,127})');
final _attribute = RegExp(
  r'''\s+([a-zA-Z_][\w.:-]{0,127})\s*=\s*(?:"([^"<]*)"|'([^'<]*)')''',
);
final _endTag = RegExp(r'\s*(/?)>');
final _badChar = RegExp(
  r'[\x00-\x08\x0b\x0c\x0e-\x1f\ud800-\udfff\ufffe\uffff]',
  unicode: true,
);
final _entity = RegExp(
  r'&(amp|lt|gt|quot|apos|#x[0-9a-fA-F]{1,8}|#[0-9]{1,10});|&',
);

String _unescape(String raw) => raw.replaceAllMapped(_entity, (match) {
  final name = match[1];
  if (name == null) throw _badXml;
  switch (name) {
    case 'amp':
      return '&';
    case 'lt':
      return '<';
    case 'gt':
      return '>';
    case 'quot':
      return '"';
    case 'apos':
      return "'";
  }
  final code = name.startsWith('#x')
      ? int.parse(name.substring(2), radix: 16)
      : int.parse(name.substring(1));
  if (code > 0x10ffff) throw _badXml;
  final value = String.fromCharCode(code);
  if (_badChar.hasMatch(value)) throw _badXml;
  return value;
});

// Excel 在文本内用 _xHHHH_ 表示 UTF-16 码元。只解一层，保留转义过的字面量。
final _excelEscape = RegExp(r'_x([A-Fa-f0-9]{4})_');

String _cellString(String raw) {
  final text = raw.replaceAllMapped(
    _excelEscape,
    (m) => String.fromCharCode(int.parse(m[1]!, radix: 16)),
  );
  if (_badChar.hasMatch(text)) {
    throw const FormatException('工作簿含有无法识别的控制字符或无效字符。');
  }
  return text;
}

/// 开标签提供属性，闭标签提供 t 或 v 里的原文，自闭标签也按此顺序返回。
typedef _Tag = ({String path, Map<String, String> attributes, String? value});

Iterable<_Tag> _tags(String xml, String root) sync* {
  if (_badChar.hasMatch(xml)) throw _badXml;
  final stack = <String>[];
  final paths = <String>[];
  var hasRoot = false;
  var pos = 0;
  StringBuffer? text;
  while (pos < xml.length) {
    if (xml.codeUnitAt(pos) != 60) {
      var end = xml.indexOf('<', pos);
      if (end < 0) end = xml.length;
      final raw = xml.substring(pos, end);
      if (stack.isEmpty && raw.trim().isNotEmpty) throw _badXml;
      if (text != null) {
        if (raw.length > 32767 * 13) throw const FormatException('单元格文字过长。');
        text.write(_unescape(raw));
        if (text.length > 32767) throw const FormatException('单元格文字过长。');
      }
      pos = end;
      continue;
    }
    if (xml.startsWith('<!--', pos) || xml.startsWith('<?', pos)) {
      final comment = xml.startsWith('<!--', pos);
      final stop = comment ? '-->' : '?>';
      final end = xml.indexOf(stop, pos + (comment ? 4 : 2));
      if (end < 0) throw _badXml;
      pos = end + stop.length;
      continue;
    }
    if (xml.startsWith('<![CDATA[', pos)) {
      final end = xml.indexOf(']]>', pos + 9);
      if (stack.isEmpty || end < 0) throw _badXml;
      if (text != null) {
        if (text.length + end - pos - 9 > 32767) {
          throw const FormatException('单元格文字过长。');
        }
        text.write(xml.substring(pos + 9, end));
      }
      pos = end + 3;
      continue;
    }

    final tag = _tagName.matchAsPrefix(xml, pos);
    if (tag == null) throw _badXml;
    final closing = tag[1] == '/';
    final name = tag[2]!;
    pos = tag.end;
    final attributes = <String, String>{};
    if (!closing) {
      if (text != null || stack.length >= 48) throw _badXml;
      while (true) {
        final attribute = _attribute.matchAsPrefix(xml, pos);
        if (attribute == null) break;
        final key = attribute[1]!;
        if (attributes.length >= 256 ||
            attributes.containsKey(key) ||
            attribute.end - pos > 65536) {
          throw _badXml;
        }
        attributes[key] = _unescape(attribute[2] ?? attribute[3]!);
        pos = attribute.end;
      }
    }
    final end = _endTag.matchAsPrefix(xml, pos);
    if (end == null) throw _badXml;
    pos = end.end;
    final empty = end[1] == '/';
    if (!closing) {
      final local = name.substring(name.lastIndexOf(':') + 1);
      if (stack.isEmpty) {
        if (hasRoot || local != root) throw _badXml;
        hasRoot = true;
      }
      stack.add(name);
      paths.add(paths.isEmpty ? local : '${paths.last}/$local');
      if (local == 't' || local == 'v') text = StringBuffer();
      yield (path: paths.last, attributes: attributes, value: null);
      if (!empty) continue;
    } else if (empty || stack.isEmpty || stack.last != name) {
      throw _badXml;
    }
    stack.removeLast();
    yield (
      path: paths.removeLast(),
      attributes: const <String, String>{},
      value: text?.toString() ?? '',
    );
    text = null;
  }
  if (!hasRoot || stack.isNotEmpty) throw _badXml;
}

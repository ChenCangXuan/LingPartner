part of 'desktop_documents.dart';

const _tooManyParts = FormatException('XLSX 内部文件过多或名称过长，请精简工作簿。');
const _badZip = FormatException('无法解压或校验 XLSX，请确认文件完整且未加密。');

/// 只取工作簿、关系表、首张表和按需使用的共享文本。压缩包路径只作内存索引。
final class _WorkbookParts {
  final _entries = <String, ZipFileHeader>{};

  _WorkbookParts(Uint8List bytes) {
    if (bytes.length >= 4 && bytes[0] == 0xd0 && bytes[1] == 0xcf) {
      throw const FormatException('请先将旧版或加密工作簿另存为未加密的 XLSX。');
    }
    try {
      final input = InputMemoryStream(bytes);
      for (final entry in ZipDirectory().headers(input, verify: true)) {
        final name = entry.filename;
        if (_entries.length >= 1024 || name.length > 512) {
          throw _tooManyParts;
        }
        if (_entries.containsKey(name)) throw _badZip;
        _entries[name] = entry;
      }
    } on FormatException catch (error) {
      if (identical(error, _tooManyParts)) rethrow;
      throw _badZip;
    } catch (_) {
      throw _badZip;
    }
    if (_entries.isEmpty) throw _badZip;
  }

  String xml(String key, int limit) {
    final entry = _entries[key];
    if (entry == null) throw const FormatException('XLSX 缺少工作表或必要的内部文件。');
    if (entry.uncompressedSize < 0 || entry.uncompressedSize > limit) {
      throw const FormatException('XLSX 内部文件解压后过大，请拆分工作簿。');
    }
    try {
      final file = entry.file!;
      if (file.flags.isOdd ||
          entry.generalPurposeBitFlag.isOdd ||
          file.uncompressedSize != entry.uncompressedSize ||
          (file.compressionMethod != CompressionType.none &&
              file.compressionMethod != CompressionType.deflate)) {
        throw _badZip;
      }
      // archive 按 uncompressedSize 限制实际输出并在 verify 时检查长度及 CRC。
      file.verify = true;
      return utf8.decode(file.getStream().toUint8List());
    } catch (_) {
      throw _badZip;
    }
  }
}

String _readWorkbook(Uint8List bytes) {
  final parts = _WorkbookParts(bytes);
  const metaLimit = 512 * 1024;
  final book = parts.xml('xl/workbook.xml', metaLimit);
  String? firstId;
  for (final tag in _tags(book, 'workbook')) {
    if (tag.path != 'workbook/sheets/sheet' ||
        tag.value != null ||
        firstId != null) {
      continue;
    }
    for (final entry in tag.attributes.entries) {
      if (entry.key.endsWith(':id') || entry.key == 'id') {
        firstId = entry.value;
        break;
      }
    }
    if (firstId == null || firstId.isEmpty) throw _badXml;
  }
  if (firstId == null) throw const FormatException('工作簿中没有工作表。');

  final links = parts.xml('xl/_rels/workbook.xml.rels', metaLimit);
  String? sheet;
  String? strings;
  for (final tag in _tags(links, 'Relationships')) {
    if (tag.path != 'Relationships/Relationship' || tag.value != null) continue;
    final attr = tag.attributes;
    final type = attr['Type'];
    if (attr['Id'] == firstId) {
      if (sheet != null || (type != null && !type.endsWith('/worksheet'))) {
        throw const FormatException('首个工作表类型或关联信息无效。');
      }
      sheet = _partName(attr);
    } else if (type != null && type.endsWith('/sharedStrings')) {
      if (strings != null) throw _badXml;
      strings = _partName(attr);
    }
  }
  if (sheet == null) throw const FormatException('找不到首个工作表对应的内容。');
  late final shared = _readShared(
    parts.xml(strings ?? 'xl/sharedStrings.xml', 4 * _mib),
  );
  return _sheetText(parts.xml(sheet, _maxSheetBytes), (index) {
    if (index < 0 || index >= shared.length) {
      throw const FormatException('工作表引用了不存在的共享文本。');
    }
    return shared[index];
  });
}

String _partName(Map<String, String> attributes) {
  final target = attributes['Target'];
  if (attributes['TargetMode'] == 'External' ||
      target == null ||
      target.isEmpty ||
      target.contains(':') ||
      target.contains('\\') ||
      target.startsWith('//')) {
    throw const FormatException('不能读取外部工作表或无效的内部引用。');
  }
  final name = p.posix.normalize(
    target.startsWith('/') ? target.substring(1) : 'xl/$target',
  );
  if (name.startsWith('../') || name == '..') throw _badXml;
  return name;
}

List<String> _readShared(String xml) {
  final strings = <String>[];
  final current = StringBuffer();
  for (final tag in _tags(xml, 'sst')) {
    final text = tag.value;
    if (text == null) continue;
    if (tag.path == 'sst/si/t' || tag.path == 'sst/si/r/t') {
      current.write(text);
      if (current.length > 32767) throw const FormatException('共享文本超过单元格长度上限。');
    } else if (tag.path == 'sst/si') {
      if (strings.length >= _maxCells) {
        throw const FormatException('工作簿共享文本超过 10 万条。');
      }
      strings.add(_cellString(current.toString()));
      current.clear();
    }
  }
  return strings;
}

const _rowPath = 'worksheet/sheetData/row';
const _cellPath = '$_rowPath/c';
final _reference = RegExp(r'^([A-Za-z]{1,3})([1-9]\d{0,6})$');
final _number = RegExp(r'^[+-]?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][+-]?\d+)?$');

int _columnOf(String ref, int row) {
  final match = _reference.firstMatch(ref);
  if (match == null || int.parse(match[2]!) != row) {
    throw const FormatException('工作表单元格坐标与行号不符。');
  }
  var column = 0;
  for (final letter in match[1]!.toUpperCase().codeUnits) {
    column = column * 26 + letter - 64;
  }
  return column;
}

String _sheetText(String xml, String Function(int) shared) {
  final table = _TableText();
  var row = 0;
  var column = 0;
  var type = '';
  var formula = false;
  String? value;
  final inline = StringBuffer();
  for (final tag in _tags(xml, 'worksheet')) {
    final text = tag.value;
    if (text == null) {
      final ref = tag.attributes['r'];
      switch (tag.path) {
        case _rowPath:
          row = ref == null ? row + 1 : int.tryParse(ref) ?? -1;
          table.row(row);
          column = 0;
        case _cellPath:
          column = ref == null ? column + 1 : _columnOf(ref, row);
          type = tag.attributes['t'] ?? 'n';
          inline.clear();
          formula = false;
          value = null;
        case '$_cellPath/f':
          formula = true;
      }
    } else {
      switch (tag.path) {
        case '$_cellPath/is/t':
        case '$_cellPath/is/r/t':
          inline.write(text);
          if (inline.length > 32767) {
            throw const FormatException('表格文本超过单元格长度上限。');
          }
        case '$_cellPath/v':
          if (value != null) throw _badXml;
          value = text;
        case _cellPath:
          if (formula && (value == null || value.isEmpty)) {
            throw const FormatException('公式缺少已保存的结果，请先在表格软件中重算并保存。');
          }
          table.cell(
            column,
            type == 'inlineStr'
                ? _cellString(inline.toString())
                : _cachedValue(type, value, shared),
          );
      }
    }
  }
  return table.finish();
}

String _cachedValue(String type, String? raw, String Function(int) shared) {
  if (raw == null || raw.isEmpty) {
    if (type == 's') throw const FormatException('单元格缺少共享文本编号。');
    return '';
  }
  final value = raw.trim();
  switch (type) {
    case 's':
      return shared(int.tryParse(value) ?? -1);
    case 'str':
      return _cellString(raw);
    case 'n':
      if (value.length > 128 ||
          !_number.hasMatch(value) ||
          double.tryParse(value)?.isFinite != true) {
        throw const FormatException('工作表中有无效的数字。');
      }
      return value;
    case 'b':
      if (value == '0' || value == 'false') return 'FALSE';
      if (value == '1' || value == 'true') return 'TRUE';
      throw const FormatException('工作表中有无效的布尔值。');
    case 'e':
    case 'd':
      return value;
    default:
      throw const FormatException('工作表中有不支持的单元格类型。');
  }
}

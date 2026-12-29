part of 'desktop_documents.dart';

void _checkRows(List<List<Object?>> rows) {
  if (rows.isEmpty || rows.first.isEmpty) {
    throw const FormatException('请至少提供一行表头。');
  }
  if (rows.length > _maxRows) throw const FormatException('表格超过 20000 行。');
  var cells = 0;
  var characters = 0;
  for (final row in rows) {
    cells += row.length;
    if (row.length > _maxColumns || cells > _maxCells) {
      throw const FormatException('表格超过 16384 列或 10 万个单元格。');
    }
    for (final item in row) {
      if (item is String) {
        characters += item.length;
        if (item.length > 32767 || characters > _mib) {
          throw const FormatException('单元格或表格文字过长，请拆分后再保存。');
        }
        if (_badChar.hasMatch(item)) {
          throw const FormatException('单元格含有无法写入 XLSX 的控制字符或无效字符。');
        }
      } else if (item is num) {
        if (!item.isFinite) throw const FormatException('表格中有非有限数字。');
        if (item is int &&
            (item > 999999999999999 || item < -999999999999999)) {
          throw const FormatException('超过 15 位的整数请按文本提供，以免表格软件丢失精度。');
        }
      } else if (item != null && item is! bool) {
        throw const FormatException('单元格仅支持文本、数字、布尔值或空值。');
      }
    }
  }
}

String _columnName(int index) {
  var name = '';
  while (index > 0) {
    index--;
    name = String.fromCharCode(65 + index % 26) + name;
    index ~/= 26;
  }
  return name;
}

String _escapeCell(String value) {
  final literal = value.replaceAllMapped(
    _excelEscape,
    (m) => '_x005F_x${m[1]}_',
  );
  return const HtmlEscape(HtmlEscapeMode.element)
      .convert(literal)
      .replaceAll('\r', '&#13;');
}

int _displayWidth(String text) {
  var width = 0;
  for (final rune in text.runes) {
    width += rune >= 0x2e80 ? 2 : 1;
    if (width >= 52) return 52;
  }
  return width;
}

// 数字格式只控制显示，工作表中的 v 始终保存原值。没有金额提示时保留高精度小数。
final _decimal = RegExp(r'^-?\d+\.\d{1,2}$');
final _moneyHeader = RegExp(
  r'[$€£¥￥₹]|金额|单价|总价|价格|费用|成本|小计|合计|报价|'
  r'\b(amount|price|total|subtotal|cost|fee|balance|usd|eur|cny|gbp|jpy)\b',
  caseSensitive: false,
);

(Uint8List, String) _writeWorkbook(List<List<Object?>> rows) {
  final widths = <int>[];
  final money = <bool>[
    for (final label in rows.first)
      label is String && _moneyHeader.hasMatch(label),
  ];
  final data = StringBuffer();
  final expected = _TableText();
  for (var r = 0; r < rows.length; r++) {
    final row = rows[r];
    expected.row(r + 1);
    data.write(
      '<row r="${r + 1}"${r == 0 ? ' ht="23" customHeight="1"' : ''}>',
    );
    for (var c = 0; c < row.length; c++) {
      final item = row[c];
      final text = switch (item) {
        null => '',
        bool b => b ? 'TRUE' : 'FALSE',
        _ => item.toString(),
      };
      expected.cell(c + 1, text);
      final amount =
          item is num &&
          ((c < money.length && money[c]) ||
              (item is double && _decimal.hasMatch(text)));
      final style = r == 0 ? 1 : (amount ? 2 : 0);
      if (widths.length <= c) widths.add(12);
      final width = _displayWidth(text) + (amount ? 8 : 4);
      if (width > widths[c]) widths[c] = width;
      final address = '${_columnName(c + 1)}${r + 1}';
      data.write('<c r="$address" s="$style"');
      switch (item) {
        case null:
          data.write('/>');
        case num():
          data.write(' t="n"><v>$text</v></c>');
        case bool():
          data.write(' t="b"><v>${item ? 1 : 0}</v></c>');
        case String():
          // 包括以 =、+、-、@ 开头的文字。绝不从输入生成公式或链接。
          data.write(
            ' t="inlineStr"><is><t xml:space="preserve">${_escapeCell(item)}</t></is></c>',
          );
        default:
          throw const FormatException('不支持的单元格类型。');
      }
      if (data.length > _maxSheetBytes) throw _sheetTooLarge;
    }
    data.write('</row>');
  }
  final modelText = expected.finish();
  final columns = StringBuffer();
  for (var i = 0; i < widths.length; i++) {
    columns.write(
      '<col min="${i + 1}" max="${i + 1}" width="${widths[i]}" customWidth="1"/>',
    );
  }
  final sheet = utf8.encode('''$_declaration
<worksheet xmlns="$_main">
  <sheetViews><sheetView workbookViewId="0">
    <pane ySplit="1" topLeftCell="A2" activePane="bottomLeft" state="frozen"/>
  </sheetView></sheetViews>
  <cols>$columns</cols>
  <sheetData>$data</sheetData>
</worksheet>''');
  if (sheet.length > _maxSheetBytes) throw _sheetTooLarge;
  final archive = Archive()
    ..addFile(ArchiveFile.string('[Content_Types].xml', _types))
    ..addFile(ArchiveFile.string('_rels/.rels', _rootLinks))
    ..addFile(ArchiveFile.string('xl/workbook.xml', _workbook))
    ..addFile(ArchiveFile.string('xl/_rels/workbook.xml.rels', _bookLinks))
    ..addFile(ArchiveFile.string('xl/styles.xml', _styles))
    ..addFile(ArchiveFile.bytes('xl/worksheets/sheet1.xml', sheet));
  final bytes = ZipEncoder().encodeBytes(archive);
  if (bytes.length > _maxSheetBytes) throw _sheetTooLarge;
  return (bytes, modelText);
}

const _sheetTooLarge = FormatException('工作表超过 8 MiB，请拆分后再保存。');
const _declaration = '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>';
const _main = 'http://schemas.openxmlformats.org/spreadsheetml/2006/main';
const _rel =
    'http://schemas.openxmlformats.org/officeDocument/2006/relationships';
const _package = 'http://schemas.openxmlformats.org/package/2006';
const _mime = 'application/vnd.openxmlformats-officedocument.spreadsheetml';

const _types =
    '''$_declaration
<Types xmlns="$_package/content-types">
  <Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>
  <Default Extension="xml" ContentType="application/xml"/>
  <Override PartName="/xl/workbook.xml" ContentType="$_mime.sheet.main+xml"/>
  <Override PartName="/xl/worksheets/sheet1.xml" ContentType="$_mime.worksheet+xml"/>
  <Override PartName="/xl/styles.xml" ContentType="$_mime.styles+xml"/>
</Types>''';

const _rootLinks =
    '''$_declaration
<Relationships xmlns="$_package/relationships">
  <Relationship Id="rId1" Type="$_rel/officeDocument" Target="xl/workbook.xml"/>
</Relationships>''';

const _workbook =
    '''$_declaration
<workbook xmlns="$_main" xmlns:r="$_rel">
  <bookViews><workbookView activeTab="0"/></bookViews>
  <sheets><sheet name="Sheet1" sheetId="1" r:id="rId1"/></sheets>
</workbook>''';

const _bookLinks =
    '''$_declaration
<Relationships xmlns="$_package/relationships">
  <Relationship Id="rId1" Type="$_rel/worksheet" Target="worksheets/sheet1.xml"/>
  <Relationship Id="rId2" Type="$_rel/styles" Target="styles.xml"/>
</Relationships>''';

const _styles =
    '''$_declaration
<styleSheet xmlns="$_main">
  <fonts count="2">
    <font><sz val="11"/><name val="Calibri"/></font>
    <font><b/><sz val="11"/><color rgb="FFFFFFFF"/><name val="Calibri"/></font>
  </fonts>
  <fills count="3">
    <fill><patternFill patternType="none"/></fill>
    <fill><patternFill patternType="gray125"/></fill>
    <fill><patternFill patternType="solid"><fgColor rgb="FF185D61"/><bgColor indexed="64"/></patternFill></fill>
  </fills>
  <borders count="1"><border><left/><right/><top/><bottom/><diagonal/></border></borders>
  <cellStyleXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0"/></cellStyleXfs>
  <cellXfs count="3">
    <xf numFmtId="0" fontId="0" fillId="0" borderId="0" xfId="0"/>
    <xf numFmtId="0" fontId="1" fillId="2" borderId="0" xfId="0" applyFont="1" applyFill="1" applyAlignment="1">
      <alignment horizontal="center" vertical="center" wrapText="1"/>
    </xf>
    <xf numFmtId="4" fontId="0" fillId="0" borderId="0" xfId="0" applyNumberFormat="1"/>
  </cellXfs>
  <cellStyles count="1"><cellStyle name="Normal" xfId="0" builtinId="0"/></cellStyles>
</styleSheet>''';

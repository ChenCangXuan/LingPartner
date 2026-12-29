/// 纯 Dart Excel (`.xlsx` OOXML) 与 CSV / TSV 表格解析器（支持后台 `Isolate.run`）。
///
/// 上限约束（总方案 §2.1 #3）：
/// - 单表最多 5,000 行、全工作簿最多 250,000 单元格；
/// - 遇加密或不支持的异构压缩格式抛 [SheetFormatException]，由界面自动降级转 PDF；
/// - CSV / TSV 支持前 `2 MiB` 窗口局部截断解析（自动丢弃末尾不完整残行）。
library;

import 'dart:convert';
import 'dart:io' show ZLibDecoder;
import 'dart:isolate';
import 'dart:typed_data';

part 'spreadsheet_xlsx_part.dart';

/// 单个工作表的二维单元格矩阵。
class SheetGrid {
  const SheetGrid({
    required this.name,
    required this.rows,
    this.truncated = false,
  });

  final String name;
  final List<List<String>> rows;
  final bool truncated;

  int get columns => rows.fold<int>(
    0,
    (int widest, List<String> row) => row.length > widest ? row.length : widest,
  );

  bool get isEmpty =>
      rows.every((List<String> row) => row.every((String cell) => cell.isEmpty));
}

class SheetFormatException implements Exception {
  const SheetFormatException(this.message);
  final String message;

  @override
  String toString() => 'SheetFormatException: $message';
}

/// CSV / TSV 文本解码（自动去 UTF-8 BOM 或解析 UTF-16 LE/BE BOM）。
String decodeTableText(Uint8List bytes) {
  if (bytes.length >= 2 && bytes[0] == 0xFF && bytes[1] == 0xFE) {
    return _utf16(bytes.sublist(2), little: true);
  }
  if (bytes.length >= 2 && bytes[0] == 0xFE && bytes[1] == 0xFF) {
    return _utf16(bytes.sublist(2), little: false);
  }
  final int start =
      bytes.length >= 3 &&
          bytes[0] == 0xEF &&
          bytes[1] == 0xBB &&
          bytes[2] == 0xBF
      ? 3
      : 0;
  return utf8.decode(bytes.sublist(start), allowMalformed: true);
}

String _utf16(Uint8List bytes, {required bool little}) {
  final List<int> units = <int>[];
  for (int i = 0; i + 1 < bytes.length; i += 2) {
    units.add(
      little
          ? (bytes[i] | (bytes[i + 1] << 8))
          : ((bytes[i] << 8) | bytes[i + 1]),
    );
  }
  return String.fromCharCodes(units);
}

/// 后台 Isolate 解析 CSV / TSV 窗口。
Future<SheetGrid> parseDelimitedInBackground(
  Uint8List bytes, {
  String delimiter = ',',
  int maxRows = 5000,
  bool partial = false,
}) => Isolate.run(
  () => parseDelimited(
    decodeTableText(bytes),
    delimiter: delimiter,
    maxRows: maxRows,
    partial: partial,
  ),
);

/// RFC 4180 风格分隔符表格解析（支持双引号转义与多行单元格）。
SheetGrid parseDelimited(
  String text, {
  String delimiter = ',',
  int maxRows = 5000,
  bool partial = false,
}) {
  final List<List<String>> rows = <List<String>>[];
  List<String> row = <String>[];
  final StringBuffer field = StringBuffer();
  bool quoted = false;
  bool fieldStarted = false;
  bool truncated = false;
  final int d = delimiter.codeUnitAt(0);
  int i = 0;
  final int n = text.length;

  void endField() {
    row.add(field.toString());
    field.clear();
    fieldStarted = false;
  }

  bool endRow() {
    endField();
    rows.add(row);
    row = <String>[];
    if (rows.length >= maxRows) {
      truncated = true;
      return false;
    }
    return true;
  }

  while (i < n) {
    final int c = text.codeUnitAt(i);
    if (quoted) {
      if (c == 0x22) {
        if (i + 1 < n && text.codeUnitAt(i + 1) == 0x22) {
          field.writeCharCode(0x22);
          i += 2;
          continue;
        }
        quoted = false;
        i++;
        continue;
      }
      field.writeCharCode(c);
      i++;
      continue;
    }
    if (c == 0x22 && !fieldStarted && field.isEmpty) {
      quoted = true;
      fieldStarted = true;
      i++;
      continue;
    }
    if (c == d) {
      endField();
      i++;
      continue;
    }
    if (c == 0x0D || c == 0x0A) {
      if (c == 0x0D && i + 1 < n && text.codeUnitAt(i + 1) == 0x0A) i++;
      i++;
      if (!endRow()) break;
      continue;
    }
    field.writeCharCode(c);
    fieldStarted = true;
    i++;
  }
  if (!truncated) {
    if (quoted) {
      if (!partial) throw const SheetFormatException('unterminated quoted field');
    } else if (field.isNotEmpty || row.isNotEmpty || fieldStarted) {
      if (!partial) endRow();
    }
  }
  return SheetGrid(name: '', rows: rows, truncated: truncated || partial);
}

/// 后台 Isolate 解析 `.xlsx` OOXML 工作簿。
Future<List<SheetGrid>> parseXlsxInBackground(
  Uint8List bytes, {
  int maxCells = 250000,
  int maxRows = 5000,
}) => Isolate.run(
  () => parseXlsx(bytes, maxCells: maxCells, maxRows: maxRows),
);

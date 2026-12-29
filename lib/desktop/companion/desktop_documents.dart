import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:path/path.dart' as p;

part 'desktop_document_reader.dart';
part 'desktop_document_writer.dart';
part 'desktop_document_xml.dart';

const _mib = 1024 * 1024;
const _maxRows = 20000;
const _maxCells = 100000;
const _maxColumns = 16384;
const _maxSheetBytes = 8 * _mib;
const Set<String> _textExtensions = <String>{
  '.txt',
  '.md',
  '.markdown',
  '.csv',
  '.tsv',
};

/// 只读写上层已绑定的单个文件。上层应将返回值作为不受信任的资料处理。
abstract final class DesktopDocuments {
  /// 电脑对话附件只允许这些后缀，并共用原有 1 MiB / 8 MiB 上限。
  static ({int maxBytes, bool workbook}) limitsForPath(String source) {
    final String extension = p.extension(source).toLowerCase();
    if (extension == '.xlsx') {
      return (maxBytes: _maxSheetBytes, workbook: true);
    }
    if (_textExtensions.contains(extension)) {
      return (maxBytes: _mib, workbook: false);
    }
    throw const FormatException('支持 UTF-8 文本、Markdown、CSV、TSV 和 XLSX 文件。');
  }

  /// 纯文本保留换行和 CSV 引号。XLSX 返回首表的制表符分隔文本。
  static Future<String> read(File source) async {
    final limits = limitsForPath(source.path);
    final bytes = await _load(source, limits.maxBytes);
    return _parseAttachment(bytes, workbook: limits.workbook);
  }

  /// 手机对话的原件已在内存中完成类型及摘要校验，不把展示文件名解释为路径。
  static Future<String> readAttachment(
    Uint8List bytes, {
    required bool workbook,
  }) async {
    if (bytes.isEmpty || bytes.length > _mib) throw const FormatException();
    return _parseAttachment(bytes, workbook: workbook);
  }

  /// 本地附件已在选择时冻结摘要，这里只按同一后缀规则和原上限复核并解析。
  static Future<String> readVerifiedLocal(
    Uint8List bytes, {
    required String path,
  }) async {
    final limits = limitsForPath(path);
    if (bytes.isEmpty || bytes.length > limits.maxBytes) {
      throw const FormatException();
    }
    return _parseAttachment(bytes, workbook: limits.workbook);
  }

  static Future<String> _parseAttachment(
    Uint8List bytes, {
    required bool workbook,
  }) async {
    if (workbook) return Isolate.run(() => _readWorkbook(bytes));
    return _decodeText(bytes);
  }

  /// 首行作表头。字符串按原文写入，金额等数值应传 num。
  static Future<void> writeTable(File target, List<List<Object?>> rows) async {
    if (p.extension(target.path).toLowerCase() != '.xlsx') {
      throw const FormatException('表格文件名需要以 .xlsx 结尾。');
    }
    _checkRows(rows);
    final (bytes, expected) = await Isolate.run(() => _writeWorkbook(rows));
    await _save(target, bytes, (saved) async {
      final actual = await Isolate.run(() => _readWorkbook(saved));
      return actual == expected;
    });
  }

  static Future<void> writeText(File target, String text) async {
    if (!const {
      '.md',
      '.markdown',
      '.txt',
    }.contains(p.extension(target.path).toLowerCase())) {
      throw const FormatException('文稿文件名需要以 .md、.markdown 或 .txt 结尾。');
    }
    if (text.length > _mib) throw const FormatException('文稿超过 1 MiB，请分段保存。');
    final bytes = utf8.encode(text);
    if (bytes.length > _mib) throw const FormatException('文稿超过 1 MiB，请分段保存。');
    final expected = text.startsWith('\ufeff') ? text.substring(1) : text;
    if (_decodeText(bytes) != expected) {
      throw const FormatException('文稿含有无效的 Unicode 字符。');
    }
    await _save(target, bytes, (saved) async => _decodeText(saved) == expected);
  }

  static String _decodeText(Uint8List bytes) {
    try {
      final text = utf8.decode(bytes);
      if (!text.contains('\x00')) return text;
    } on FormatException {
      // 不把解码器附带的原文和偏移传给上层。
    }
    throw const FormatException('无法读取文本，请先另存为 UTF-8 纯文本。');
  }

  static Future<bool> _regular(File file) async {
    try {
      return await FileSystemEntity.type(file.path, followLinks: false) ==
          FileSystemEntityType.file;
    } on FileSystemException {
      return false;
    }
  }

  static Future<Uint8List> _load(File file, int limit) async {
    if (!await _regular(file)) {
      throw const FileSystemException('请选择存在的普通文件，不能读取链接或目录。');
    }
    try {
      final bytes = BytesBuilder(copy: false);
      await for (final chunk in file.openRead()) {
        if (bytes.length + chunk.length > limit) {
          throw FormatException('文件超过 ${limit ~/ _mib} MiB，请拆分后再读取。');
        }
        bytes.add(chunk);
      }
      return bytes.takeBytes();
    } on FileSystemException {
      throw const FileSystemException('无法读取文件，请检查文件是否存在并允许读取。');
    }
  }

  static Future<void> _save(
    File target,
    Uint8List bytes,
    Future<bool> Function(Uint8List) verify,
  ) async {
    // 独占创建是唯一写入入口。失败时绝不打开同名文件进行写入。
    try {
      await target.create(exclusive: true);
    } on PathExistsException {
      throw const FileSystemException('同名文件已存在，请更换文件名。');
    } on FileSystemException {
      throw const FileSystemException('无法新建文件，请检查目标目录和写入权限。');
    }

    if (!await _regular(target)) {
      throw const FileSystemException('新建文件已发生变化，已停止写入。');
    }
    var started = false;
    try {
      final handle = await target.open(mode: FileMode.append);
      try {
        if (await handle.length() != 0) {
          throw const FileSystemException('目标文件已发生变化。');
        }
        started = true;
        await handle.writeFrom(bytes);
        await handle.flush();
      } finally {
        await handle.close();
      }
      final saved = await _load(target, bytes.length);
      if (saved.length == bytes.length &&
          _matches(saved, bytes) &&
          await verify(saved)) {
        return;
      }
    } on FileSystemException {
      // 下方统一报告，避免暴露私人路径。
    } on FormatException {
      // 成品无法重新解析时也不能报告成功。
    }
    if (!started) throw const FileSystemException('目标不可写或已发生变化，未写入内容。');
    // 只清理本轮已开始写入且仍与写入内容相符的文件。
    try {
      final partial = await _load(target, bytes.length);
      if (_matches(partial, bytes)) await target.delete();
    } on FileSystemException {
      // 无法确认归属或无法清理时保留现场。
    } on FormatException {
      // 文件已变大。
    }
    throw const FileSystemException('写入或回读校验失败，请检查文件和可用空间。');
  }

  static bool _matches(Uint8List actual, Uint8List expected) {
    for (var i = 0; i < actual.length; i++) {
      if (actual[i] != expected[i]) return false;
    }
    return true;
  }
}

/// 保留稀疏坐标。引号、换行和制表符按 CSV 的双引号规则转义。
final class _TableText {
  final _out = StringBuffer();
  int _row = 0;
  int _column = 0;
  int _cells = 0;

  void row(int number) {
    if (number <= _row || number > _maxRows) {
      throw const FormatException('表格行号无效或超过 20000 行，请拆分表格。');
    }
    _out.write('\n' * (number - (_row == 0 ? 1 : _row)));
    _checkLength();
    _row = number;
    _column = 0;
  }

  void cell(int column, String value) {
    if (_row == 0 || column <= _column || column > _maxColumns) {
      throw const FormatException('表格单元格坐标无效或列顺序错误。');
    }
    if (++_cells > _maxCells || value.length > 32767) {
      throw const FormatException('表格超过 10 万个单元格或单元格超过 32767 个字符。');
    }
    _out.write('\t' * (column - (_column == 0 ? 1 : _column)));
    _column = column;
    if (value.contains(_quoted)) {
      _out.write('"${value.replaceAll('"', '""')}"');
    } else {
      _out.write(value);
    }
    _checkLength();
  }

  void _checkLength() {
    if (_out.length > _mib) {
      throw const FormatException('表格展开后超过 1048576 个字符，请拆分表格。');
    }
  }

  static final _quoted = RegExp(r'[\t\r\n"]');

  String finish() {
    final text = _out.toString();
    if (text.trim().isEmpty) throw const FormatException('首个工作表没有可读取的内容。');
    return text;
  }
}

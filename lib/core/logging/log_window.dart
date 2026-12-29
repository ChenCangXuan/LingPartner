import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

/// Shared reader for the existing bundle and phone log files. A running
/// process may continue writing a previous day's shard after midnight.
abstract final class LogWindow {
  static Future<List<File>> shards(
    Directory dir,
    String channel, {
    String? day,
  }) async {
    final result = <File>[];
    if (!await dir.exists() || await FileSystemEntity.isLink(dir.path)) {
      return result;
    }
    final date = day ?? r'\d{8}';
    final pattern = RegExp(
      '^${RegExp.escape(channel)}-$date'
      r'(?:-\d+)?\.log$',
    );
    await for (final item in dir.list(followLinks: false)) {
      if (item is File && pattern.hasMatch(p.basename(item.path))) {
        result.add(item);
      }
    }
    result.sort((a, b) {
      final left = p
          .basenameWithoutExtension(a.path)
          .split('-')
          .skip(channel.split('-').length)
          .toList();
      final right = p
          .basenameWithoutExtension(b.path)
          .split('-')
          .skip(channel.split('-').length)
          .toList();
      final byDay = left.first.compareTo(right.first);
      if (byDay != 0) return byDay;
      return (left.length == 1 ? 1 : int.tryParse(left.last) ?? 0).compareTo(
        right.length == 1 ? 1 : int.tryParse(right.last) ?? 0,
      );
    });
    return result;
  }

  static Stream<({DateTime? at, String text})> lines(
    File file,
    DateTime since, {
    DateTime? until,
    void Function()? onMalformed,
  }) async* {
    if (await FileSystemEntity.type(file.path, followLinks: false) !=
        FileSystemEntityType.file) {
      throw const FileSystemException();
    }
    final end = await file.length();
    await for (final text
        in file
            .openRead(0, end)
            .transform(Utf8Decoder(allowMalformed: onMalformed != null))
            .transform(const LineSplitter())) {
      if (onMalformed != null && text.contains('\uFFFD')) {
        onMalformed();
        continue;
      }
      final at = timestampOf(text);
      if (at != null &&
          (at.isBefore(since) || (until != null && at.isAfter(until)))) {
        continue;
      }
      yield (at: at, text: text);
    }
  }

  /// 解析日志行首的时间戳。**新格式与旧格式都要能读**（P8 缺陷 7）。
  ///
  /// | 形态 | 出处 |
  /// |---|---|
  /// | `2026-11-07T02:38:04.123+08:00` | 本波起的 `AppLogger`（本地时间 + 偏移） |
  /// | `2026-11-07 02:38:04.123` | 本波之前的 `AppLogger`（无时区） |
  ///
  /// 旧格式**按本地时间**解释（它当初就是本地钟写的）；新格式的偏移由
  /// `DateTime.parse` 自带。返回 null 表示「这行没有可解析的时间头」，
  /// 调用方按「无法判定窗口」处理——**不猜**（把它当成窗口内会让窗口失真）。
  static DateTime? timestampOf(String line) {
    // 日志行以 ISO8601 时间戳起头（`13` §13.2.1 的格式）。
    //
    // 用一条受限的正则取「日期 + 时间 + 可选小数 + 可选偏移」，而不是
    // `substring(0, 19)`：旧实现把偏移截掉了，新格式下会把 `+08:00`
    // 当成正文的一部分，且对 `T` 与空格两种分隔符只有一种能过。
    final RegExpMatch? match = _logTimestampPattern.firstMatch(line);
    if (match == null) return null;
    final String date = match.group(1)!;
    final String time = match.group(2)!;
    final String fraction = match.group(3) ?? '';
    final String offset = match.group(4) ?? '';
    final String normalized =
        '${date}T$time${fraction.isEmpty ? '' : fraction}$offset';
    final DateTime? parsed = DateTime.tryParse(normalized);
    if (parsed == null) return null;
    // 无偏移的旧格式：按**本地时间**解释（当初就是这么写的）。
    return offset.isEmpty ? parsed.toLocal() : parsed;
  }

  static final RegExp _logTimestampPattern = RegExp(
    r'^(\d{4}-\d{2}-\d{2})[T ](\d{2}:\d{2}:\d{2})(\.\d{1,6})?(Z|[+-]\d{2}:\d{2})?',
  );
}

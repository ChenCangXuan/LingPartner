import '../../../features/task/domain/task_time_of_day.dart';
import 'phone_schedule_model.dart';

/// A conservative shortcut in the composer. Sending a normal message always
/// remains available. Neither parsing nor opening a draft schedules anything.
PhoneSchedule? parsePhoneScheduleDraft(String text) {
  if (text.length > 240 ||
      text.trim() != text ||
      text.contains(RegExp(r'[\n\r;；?？]'))) {
    return null;
  }
  const marker = '提醒我';
  final action = text.indexOf(marker);
  if (action <= 0 || text.lastIndexOf(marker) != action) return null;
  final message = text
      .substring(action + marker.length)
      .replaceFirst(RegExp(r'^[，,：:\s]+'), '');
  if (message.isEmpty ||
      message.runes.length > 120 ||
      _ambiguous.hasMatch(message)) {
    return null;
  }
  final parts = message.split(RegExp('[，,。！!]'));
  final cue = parts.firstWhere(
    (piece) => _cue.hasMatch(piece.trim()),
    orElse: () => parts.first,
  );
  final title = cue.trim().replaceFirst(_cue, '').trim();
  if (title.isEmpty ||
      title.runes.length > 24 ||
      !RegExp(r'[\p{L}\p{N}]', unicode: true).hasMatch(title)) {
    return null;
  }
  final before = text
      .substring(0, action)
      .replaceAllMapped(
        RegExp('[０-９：]'),
        (m) => String.fromCharCode(m[0]!.codeUnitAt(0) - 0xfee0),
      );
  final header = _header.firstMatch(before);
  if (header == null) return null;
  final repeat = header[1]!;
  final days = _weekdays(repeat);
  if (days == null) return null;
  final time = _minutes(switch (repeat) {
    '每晚' => '晚上${header[2]}',
    '每早' => '早上${header[2]}',
    _ => header[2]!,
  });
  if (time == null) return null;
  return PhoneSchedule(
    id: '',
    revision: 0,
    title: title,
    message: message,
    minuteOfDay: time,
    weekdays: days,
    enabled: true,
  );
}

final _cue = RegExp(r'^(?:别忘了|不要忘记|记得|记住|别忘记|请记得)');
final _ambiguous = RegExp(
  r'^(?:们|老公|老婆|妈妈|爸爸|同事|朋友|家人|孩子|弟弟|妹妹|哥哥|姐姐)|'
  r'吗[。！!]?$|能不能|可不可以|好不好|是否|如果|假如|要是|一旦|除非|只有|有空时|的话|'
  r'到(?:下周|周末|月底|年底)|为止|连续|持续|仅限|有效期|'
  r'[,，]\s*(?:再|每|另外|还要|不要|取消|请|帮我)|然后|顺便|并且|并(?:修改|打开|取消|创建|发送)',
);

const _device = r'(?:在手机上|在手机里|用手机|通过手机)?';
final _header = RegExp(
  '^请?(?:帮我)?$_device'
  r'((?:每个?工作日|每个?周末|周末每[天日]|每[天日晚早])|'
  r'每(?:周|星期|礼拜)[一二三四五六日天、,，和及到至周星期礼拜\-~—]{1,36})'
  r'\s*([^\s]+?)\s*'
  '$_device\\s*\$',
);

List<int>? _weekdays(String repeat) {
  if (repeat.contains('工作日')) return const [1, 2, 3, 4, 5];
  if (repeat.contains('周末')) return const [6, 7];
  if (const {'每天', '每日', '每晚', '每早'}.contains(repeat)) {
    return const [1, 2, 3, 4, 5, 6, 7];
  }
  final items = repeat
      .substring(1)
      .replaceAll(RegExp(r'星期|礼拜|周'), '')
      .replaceAll('天', '日');
  const names = '一二三四五六日';
  final days = <int>{};
  for (final piece in items.split(RegExp(r'[、,，和及]'))) {
    final range = piece.split(RegExp(r'[至到\-~—]'));
    if (range.length == 2 &&
        range.every((d) => d.length == 1 && names.contains(d))) {
      final first = names.indexOf(range.first) + 1;
      final last = names.indexOf(range.last) + 1;
      if (first > last) return null;
      for (var i = first; i <= last; i++) {
        days.add(i);
      }
    } else if (range.length == 1 && piece.isNotEmpty) {
      for (final d in piece.split('')) {
        final day = names.indexOf(d) + 1;
        if (day == 0) return null;
        days.add(day);
      }
    } else {
      return null;
    }
  }
  return days.isEmpty ? null : (days.toList()..sort());
}

final _clock = RegExp(
  r'^(凌晨|清晨|早上|上午|中午|下午|傍晚|晚上|晚间|夜里)?'
  r'([0-9零〇一二两三四五六七八九十]{1,3})'
  r'(?::([0-9]{2})|[点时](半|整|一刻|三刻|[0-9零〇一二两三四五六七八九十]{1,3}分?)?)$',
);
int? _number(String value) {
  if (RegExp(r'^\d{1,2}$').hasMatch(value)) return int.parse(value);
  final s = value.replaceAll('〇', '零').replaceAll('两', '二');
  const digits = '零一二三四五六七八九';
  if (s.length == 1 && digits.contains(s)) return digits.indexOf(s);
  if (s.length == 2 && s.startsWith('零') && digits.contains(s[1])) {
    return digits.indexOf(s[1]);
  }
  final m = RegExp(r'^([一二三四五六七八九]?)十([一二三四五六七八九]?)$').firstMatch(s);
  if (m == null) return null;
  return (m[1]!.isEmpty ? 1 : digits.indexOf(m[1]!)) * 10 +
      digits.indexOf(m[2]!);
}

int? _minutes(String label) {
  final match = _clock.firstMatch(label);
  if (match == null) return null;
  final hour = _number(match[2]!);
  final minute = switch (match[3] ?? match[4]) {
    null || '整' => 0,
    '半' => 30,
    '一刻' => 15,
    '三刻' => 45,
    final String s => _number(s.replaceAll('分', '')),
  };
  if (hour == null || minute == null || minute > 59) return null;
  final h = switch (match[1]) {
    null
        when match[3] != null ||
            hour == 0 ||
            hour >= 13 ||
            RegExp(r'^0\d$').hasMatch(match[2]!) =>
      hour,
    '凌晨' || '清晨' || '早上' || '上午' when hour < 12 => hour,
    '中午' when hour == 11 || hour == 12 => hour,
    '中午' when hour == 1 || hour == 2 => hour + 12,
    '下午' when hour >= 1 && hour <= 6 => hour + 12,
    '晚上' || '晚间' || '夜里' when hour == 12 => 0,
    '晚上' || '晚间' || '夜里' || '傍晚' when hour >= 5 && hour <= 11 => hour + 12,
    _ => null,
  };
  if (h == null) return null;
  final parsed = TaskTimeOfDay.parse('$h:${minute.toString().padLeft(2, '0')}');
  return parsed == null ? null : parsed.$1 * 60 + parsed.$2;
}

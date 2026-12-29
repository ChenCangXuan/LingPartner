import '../../business/logical_day.dart';
import '../../core/partner/todo_batch.dart';

/// 由 DesktopTodoCountdown 在核实本人来源和授权后调用。偏好本身不能
/// 证明这句话是指令。每一项都必须从原话按顺序读出，不能拿草稿补全缺词。
bool matchesPersonalTodoRequest(
  String text,
  TodoBatch batch, {
  required DateTime created,
  required DateTime now,
}) {
  if (LogicalDay.isLateNight(created) ||
      text.length > 300 ||
      batch.items.length > 4 ||
      batch.body.runes.length > 180) {
    return false;
  }
  final raw = text.trim().replaceFirst(RegExp(r'[。！!]$'), '');
  final create = _create.firstMatch(raw);
  final request = create ?? _record.firstMatch(raw);
  final count = create?[1];
  if (count != null &&
      (count.isEmpty ? 1 : _number(count)) != batch.items.length) {
    return false;
  }
  final canBeUnscheduled =
      create != null && _listBoundary.hasMatch(raw.substring(create.end));
  final source = request == null
      ? raw.replaceFirst(RegExp(r'^请?(?:帮我)?'), '')
      : raw
            .substring(request.end)
            .trimLeft()
            .replaceFirst(_separator, '')
            .trimLeft();

  // 每次核对都用同一份草稿的本地日期。跨午夜时只重查是否过期或必须询问。
  final today = LogicalDay.logicalTodayAt(created);
  final times = <DateTime>{};
  var index = 0;
  for (final sentence in source.split(RegExp(r'[；;\n]'))) {
    DateTime? previous;
    for (final part in sentence.split(RegExp(r'[，,、]'))) {
      if (index >= batch.items.length) return false;
      final item = batch.items[index];
      final title = item['title'] as String;
      if (item['body'] != title || !_safeTitle(title)) return false;
      final line = part.trim().replaceFirstMapped(
        RegExp(r'^([今明])早上?'),
        (m) => '${m[1]}天早上',
      );
      final day = _date.firstMatch(line);
      final rest = line.substring(day?.end ?? 0).trimLeft();
      final clock = _clock.firstMatch(rest);
      final start = item['start'] as String?;
      if (clock == null) {
        // 只有明确新建待办才允许不排期。日期单独写入会被当成零点。
        if (!canBeUnscheduled ||
            day != null ||
            start != null ||
            line != title) {
          return false;
        }
        previous = null;
      } else {
        var phrase = rest.substring(clock.end).trimLeft();
        final remind = _remind.firstMatch(phrase);
        if (index == 0 && request == null && remind == null) return false;
        if (remind != null) phrase = phrase.substring(remind.end).trimLeft();
        if (phrase != title || start == null || !_localMinute.hasMatch(start)) {
          return false;
        }
        // TodoBatch 已校验日历合法性。这里另核对原话，不接受时区转换、
        // 非零秒、自动进位或自行选择上午/下午。
        final target = DateTime.parse(start);
        final date = LogicalDay.calendarDateOf(target);
        if (!_sameDate(day, today, previous, date) ||
            !_sameClock(clock, target) ||
            !times.add(target) ||
            !target.isAfter(now) ||
            LogicalDay.isLateNight(target) ||
            LogicalDay.checkLateNightSchedule(
              now: now,
              target: target,
              awakeSinceEvening: true,
            ).requiresAskBeforeWrite) {
          return false;
        }
        previous = date;
      }
      index++;
    }
  }
  // 不猜测未标时间的一项是否也承接前面的日程。
  return index == batch.items.length &&
      (times.isEmpty || times.length == index);
}

/// 已由原发起端明确逐项修改，重新预告前仍检查时间歧义和清单长度。
bool eligibleEditedTodos(TodoBatch batch, DateTime now) {
  if (LogicalDay.isLateNight(now) ||
      batch.items.length > 4 ||
      batch.body.runes.length > 180) {
    return false;
  }
  final times = <DateTime>{};
  for (final item in batch.items) {
    if (!_safeTitle(item['title'] as String)) return false;
    final start = item['start'] as String?;
    if (start == null) continue;
    if (!_localMinute.hasMatch(start)) return false;
    final target = DateTime.parse(start);
    if (!target.isAfter(now) ||
        !times.add(target) ||
        LogicalDay.isLateNight(target) ||
        LogicalDay.checkLateNightSchedule(
          now: now,
          target: target,
          awakeSinceEvening: true,
        ).requiresAskBeforeWrite) {
      return false;
    }
  }
  return times.isEmpty || times.length == batch.items.length;
}

final _create = RegExp(
  r'^请?(?:(?:帮我|为我|给我)(?:新建|新增|创建|添加|加|记一下|记下|记)(?:我的|个人)?'
  r'|(?:新建|新增|创建|添加)(?:我的|个人))'
  r'(?:([一二两三四1-4]?)[个条项])?待办(?:事项)?',
);
final _record = RegExp(r'^请?(?:(?:帮我|为我|给我)(?:记一下|记下|记上)|(?:帮我)?提醒我)');
final _listBoundary = RegExp(r'^[：:，,\s]');
final _separator = RegExp(r'^[：:，,]');
final _remind = RegExp(r'^(?:请)?(?:帮我)?提醒我[：:]?');
final _localMinute = RegExp(r'^\d{4}-\d\d-\d\dT\d\d:\d\d(?::00)?$');

// 只收一段原样的短语。即使模型把引用、改口、其他命令等逐字当作标题，
// 也不能据此使整批获得倒计时。检查时合并空格，比较时仍逐字匹配。
final _phrase = RegExp(r'^[\u4e00-\u9fff][\u4e00-\u9fffA-Za-z0-9 ]{0,39}$');
final _uncertain = RegExp(
  r'不|别|暂缓|取消|暂停|等一下|等会|禁止|算了|如果|假如|假设|是否|能否|可否|要么|或|还是|'
  r'也许|可能|大概|大约|左右|待定|暂定|有空|看情况|[吗呢]|怎么|什么|比如|例如|'
  r'引用|示例|演示|测试|模拟|示范|举例|预览|草稿|原文|原话|转述|说|群里|消息里',
);
final _otherAction = RegExp(
  r'删|改|更新|撤销|清空|清除|移除|标为|标记|关闭|打开|启动|执行|运行|查询|查一下|搜索|'
  r'播放|拨打|打电话|转账|付款|下单|转发|发送|发给|发消息|发短信|发邮件|通知|告诉|转告|联系|'
  r'交办|代办|指派|分配|交给|交由|委派|派给|派发|负责|安排给|他人|别人|让|叫|请|帮我|替我|'
  r'新建|新增|创建|添加|待办|提醒|记一下|记下|然后|顺便|同时|并且|以及|'
  r'^[再也并和把给替帮为发查搜]',
);
final _extraTime = RegExp(
  r'之前|之后|提前|推迟|延后|每天|每周|每月|每年|[今明昨后][天日]|[今明昨][早晚午]|'
  r'早上|早晨|清晨|上午|中午|下午|傍晚|晚上|夜里|凌晨|周[一二三四五六日天]|星期|礼拜|'
  r'本周|下周|下月|月底|周末|下次|明年|稍后|一会|过几|几点|半天|'
  r'[零〇一二三四五六七八九十两\d][年月日号点时分秒刻]|[时分秒]钟|小时|'
  r'^[零〇一二三四五六七八九十两点半刻分秒前后多至]',
);

bool _safeTitle(String title) {
  if (!_phrase.hasMatch(title)) return false;
  final compact = title.replaceAll(' ', '');
  return !_uncertain.hasMatch(compact) &&
      !_otherAction.hasMatch(compact) &&
      !_extraTime.hasMatch(compact);
}

const _num = r'(?:\d{1,2}|[零一二两三四五六七八九十]{1,3})';
final _date = RegExp(
  r'^(?:([今明后][天日]|大后天)|([本这下])(?:周|星期)([一二三四五六日天])|'
  r'(\d{4}-\d\d-\d\d)(?:T(?=\d)|(?=[ \t]))|'
  r'(?:(\d{4})年)?'
  '($_num)月($_num)[日号])',
);

int? _number(String raw) {
  const digits = '零一二三四五六七八九';
  if (raw == '两') return 2;
  if (raw.length == 1 && digits.contains(raw)) return digits.indexOf(raw);
  if (RegExp(r'^零[一二三四五六七八九]$').hasMatch(raw)) {
    return digits.indexOf(raw[1]);
  }
  final tens = RegExp(r'^([二三四五])?十([一二三四五六七八九])?$').firstMatch(raw);
  if (tens == null) return int.tryParse(raw);
  return (tens[1] == null ? 1 : digits.indexOf(tens[1]!)) * 10 +
      (tens[2] == null ? 0 : digits.indexOf(tens[2]!));
}

bool _sameDate(
  RegExpMatch? day,
  DateTime today,
  DateTime? previous,
  DateTime target,
) {
  if (day == null) return previous == target;
  if (day[1] != null) {
    final offset = switch (day[1]![0]) {
      '今' => 0,
      '明' => 1,
      '后' => 2,
      '大' => 3,
      _ => null,
    };
    if (offset == null) return false;
    return target == DateTime(today.year, today.month, today.day + offset);
  }
  if (day[2] != null) {
    final monday = LogicalDay.weekStartOf(today);
    final offset = '一二三四五六日'.indexOf(day[3]!.replaceFirst('天', '日'));
    return target ==
        DateTime(
          monday.year,
          monday.month,
          monday.day + offset + (day[2] == '下' ? 7 : 0),
        );
  }
  if (day[4] != null) return day[4] == LogicalDay.formatIsoDate(target);
  final year = day[5];
  return target.year == (year == null ? today.year : int.parse(year)) &&
      target.month == _number(day[6]!) &&
      target.day == _number(day[7]!);
}

final _clock = RegExp(
  r'^(早上|上午|中午|下午)?[ \t]*'
  r'(?:(\d{1,2})[:：](\d{2})(?::00)?|'
  '($_num)[点时](?:(整|半|一刻|三刻)|($_num)分)?)',
);

bool _sameClock(RegExpMatch clock, DateTime target) {
  final hour = _number(clock[2] ?? clock[4]!);
  final minute = switch (clock[5]) {
    '半' => 30,
    '一刻' => 15,
    '三刻' => 45,
    _ => _number(clock[3] ?? clock[6] ?? '0'),
  };
  if (hour == null || minute != target.minute) return false;
  // 只接受白天的约定读法。单说「三点」不能根据草稿倒推成下午。
  final expected = switch (clock[1]) {
    '早上' when hour >= 6 && hour <= 10 => hour,
    '上午' when hour >= 6 && hour <= 11 => hour,
    '中午' when hour == 12 => hour,
    '下午' when hour >= 1 && hour <= 6 => hour + 12,
    '下午' when hour >= 13 && hour <= 18 => hour,
    null when hour >= 8 && hour <= 18 => hour,
    null when clock[2] != null && (hour == 6 || hour == 7) => hour,
    _ => null,
  };
  return expected == target.hour;
}

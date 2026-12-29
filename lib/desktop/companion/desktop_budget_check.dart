/// 只读核对简单人民币预算。无法推断的关系留给交办者判断。
abstract final class DesktopBudgetCheck {
  static const _unit = r'(人|个|份|次|件|辆|台|天|套|张|批|项|小时)';
  static final _quantity = RegExp('^(?:数量|人数)(?:\\($_unit\\))?\$');
  static final _price = RegExp('^单价(?:\\((?:人民币)?元(?:/$_unit)?\\))?\$');
  static final _amount = RegExp(r'^(金额|预算金额|总金额|总价|小计|合计|费用)(\((人民币元|元)\))?$');
  static const _labels = {
    '项目',
    '项目名称',
    '费用项目',
    '预算项目',
    '费用名称',
    '名称',
    '品名',
    '明细',
    '类别',
    '科目',
  };
  static const _other = {'编号', '序号', '单位', '规格', '备注', '说明'};
  static final _total = RegExp(r'^(合计|总计|总金额|总额|总合计|合计金额|预算合计)(\(元\))?[:：]?$');
  static final _complex = RegExp(
    r'折|优惠|减免|抵扣|满减|赠|补贴|返现|税|调整|调价|抹零|取整|手动|人工核定|'
    r'封顶|分摊|预留|预备金|上限|余量|余额|限额|小计|汇总|合计|总计|[%％]|美元|万元|外币',
  );

  /// 首行为表头。只有能确定冲突时才抛出不含原始单元格的说明。
  static void verify(List<List<Object?>> rows) {
    if (rows.length < 2) return;
    final header = rows.first;
    int? quantity;
    int? price;
    int? amount;
    String? countUnit;
    String? rateUnit;
    final labels = <int>{};
    for (var i = 0; i < header.length; i++) {
      final cell = header[i];
      if (cell is! String) return;
      final title = _compact(cell);
      if (_quantity.firstMatch(title) case final match?) {
        if (quantity != null) return;
        quantity = i;
        countUnit = match[1];
        if (title.startsWith('人数')) {
          if (countUnit != null && countUnit != '人') return;
          countUnit = '人';
        }
      } else if (_price.firstMatch(title) case final match?) {
        if (price != null) return;
        price = i;
        rateUnit = match[1];
      } else if (_amount.hasMatch(title)) {
        if (amount != null) return;
        amount = i;
      } else if (_labels.contains(title)) {
        labels.add(i);
      } else if (!_other.contains(title)) {
        // 新列可能改变计费方式，例如天数、税率或折扣。
        return;
      }
    }
    if (amount == null) return;
    if (rateUnit != null && countUnit != null && rateUnit != countUnit) return;

    // 先看完整张表，避免在后续行才出现手工调价或分组小计时误报。
    var end = rows.length;
    for (var i = 1; i < rows.length; i++) {
      final row = rows[i];
      if (row.length != header.length) return;
      for (var j = 0; j < row.length; j++) {
        final cell = row[j];
        if (cell == null) continue;
        if (j == amount || j == price || j == quantity) {
          if (cell is! num || !cell.isFinite) return;
        } else if (cell is String) {
          final text = _compact(cell);
          if (labels.contains(j) && _total.hasMatch(text)) {
            if (i != rows.length - 1 || end != rows.length) return;
            end = i;
          } else if (_complex.hasMatch(text)) {
            return;
          }
        }
      }
    }

    var sum = BigInt.zero;
    var complete = true;
    for (var i = 1; i < end; i++) {
      final row = rows[i];
      final value = row[amount];
      if (value is! num) {
        complete = false;
        continue;
      }
      final cents = _cents(value);
      sum += cents;
      // 固定费用即使没有数量或单价，仍有明确的明细金额。
      final count = quantity == null ? null : row[quantity];
      final rate = price == null ? null : row[price];
      if (count is num && rate is num && _cents(count, rate) != cents) {
        throw FormatException('预算表第 ${i + 1} 行的金额与数量乘以单价的结果不一致，请核对。');
      }
    }
    if (complete && end > 1 && end < rows.length) {
      final total = rows[end][amount];
      if (total is num && _cents(total) != sum) {
        throw const FormatException('预算表合计与各项明细的金额之和不一致，请核对。');
      }
    }
  }

  static final _spaces = RegExp(r'\s+');
  static String _compact(String text) =>
      text.replaceAll(_spaces, '').replaceAll('（', '(').replaceAll('）', ')');

  // 从 JSON 数字的十进制表示计算，先乘再四舍五入到分。
  // 直接用 double 乘 100 会在 1.005 等半分边界上少算一分。
  static BigInt _cents(num value, [num? factor]) {
    var coefficient = BigInt.one;
    var power = 2;
    for (final number in [value, ?factor]) {
      final parts = number.toString().split('e');
      final digits = parts.first;
      final point = digits.indexOf('.');
      if (point >= 0) power -= digits.length - point - 1;
      if (parts.length == 2) power += int.parse(parts.last);
      coefficient *= BigInt.parse(digits.replaceFirst('.', ''), radix: 10);
    }
    final scale = BigInt.from(10).pow(power.abs());
    if (power >= 0) return coefficient * scale;
    final rounded = (coefficient.abs() + scale ~/ BigInt.two) ~/ scale;
    return coefficient.isNegative ? -rounded : rounded;
  }
}

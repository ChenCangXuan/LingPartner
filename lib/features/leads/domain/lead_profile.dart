/// The mandate travels through legacy storage, RPC and conversation prompts.
/// Keep the optional sections readable by older clients without a migration.
final class LeadProfile {
  const LeadProfile(
    this.mandate, {
    this.method = '',
    this.preference = '',
    this.context = '',
    this.report = '',
    this.reportEnabled = true,
  });
  final String mandate, method, preference, context, report;
  final bool reportEnabled;

  static const defaultMethod = '每件事分别委派主控';
  static const defaultReport = '风险及时说，完成后总结';
  static const _marker = '\n\n【长期分工】\n';
  static const _labels = ['工作方式', '协作偏好', '上下文建议', '向伙伴汇报', '汇报偏好'];

  String encode() {
    if ([method, preference, context, report].every((s) => s.isEmpty) &&
        reportEnabled) {
      return mandate;
    }
    final parts = [
      method,
      preference,
      context,
      reportEnabled ? '开启' : '关闭',
      report,
    ];
    return mandate +
        _marker +
        [
          for (var i = 0; i < parts.length; i++)
            '${_labels[i]}：${parts[i].replaceAll('\n', '\n  ')}',
        ].join('\n');
  }

  factory LeadProfile.read(String text) {
    final start = text.lastIndexOf(_marker);
    if (start <= 0) return LeadProfile(text);
    final rows = text
        .substring(start + _marker.length)
        .split(RegExp(r'\n(?!  )'));
    if (rows.length != _labels.length) return LeadProfile(text);
    final fields = <String>[];
    for (var i = 0; i < rows.length; i++) {
      final prefix = '${_labels[i]}：';
      if (!rows[i].startsWith(prefix)) return LeadProfile(text);
      fields.add(rows[i].substring(prefix.length).replaceAll('\n  ', '\n'));
    }
    if (!{'开启', '关闭'}.contains(fields[3])) return LeadProfile(text);
    return LeadProfile(
      text.substring(0, start),
      method: fields[0],
      preference: fields[1],
      context: fields[2],
      reportEnabled: fields[3] == '开启',
      report: fields[4],
    );
  }
}

String leadToolId(String name) => switch (name.trim().toLowerCase()) {
  'antigravity' => 'agy',
  final value => value,
};
String leadToolLabel(String id) => switch (id) {
  'agy' => 'Antigravity',
  'codex' => 'Codex',
  'dsh' => 'DSH',
  _ => id,
};

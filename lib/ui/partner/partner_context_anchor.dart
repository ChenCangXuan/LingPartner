/// 全界面统一事项引用锚点（2.0「带事项引用找伙伴聊」双向闭环的共享值类型）。
///
/// 由掌控看板、待处理收件箱、任务详情页、传统清单、日历、笔记资料库与自动化规则等
/// 界面表面构造并传入伙伴快聊 / 主对话，作为输入框上方引用胶囊、消息历史元数据与
/// 发送时实时上下文深水装配的唯一载体。
///
/// 纪律：只承载结构化事项定位与轻量兜底摘要，不携带任何预设追问词列表。
library;

import 'package:flutter/foundation.dart' show immutable;

/// 界面事项引用锚点的类别闭集（六类事项；整条聊天消息回复已退役，改由气泡内联引用卡承担）。
enum PartnerContextAnchorKind {
  /// 待批权限或待答澄清问题（`HostAsk`）。
  hostAsk('host_ask'),

  /// 写链业务变更确认卡（`Plan` / 业务提案）。
  proposal('proposal'),

  /// 电脑根会话或本机后台派活根事项（`Root Mission`）。
  mission('mission'),

  /// 传统清单待办或日历排期项。
  task('task'),

  /// 笔记、资料库文档或按需视图记录。
  record('record'),

  /// 本机事件触发器或例行巡检自动化规则。
  automationRule('automation_rule');

  const PartnerContextAnchorKind(this.wireValue);

  /// 持久化与传输使用的稳定协议串。
  final String wireValue;

  /// 容错解析协议串或枚举名；无法识别时返回 null。
  static PartnerContextAnchorKind? tryParse(Object? raw) {
    if (raw is! String) return null;
    final String normalized = raw.trim();
    if (normalized.isEmpty) return null;
    for (final PartnerContextAnchorKind value
        in PartnerContextAnchorKind.values) {
      if (value.wireValue == normalized || value.name == normalized) {
        return value;
      }
    }
    return null;
  }
}

/// 不可变的界面事项引用锚点。
///
/// 可直接序列化写入 `SessionEntry` 元数据及 `HomeShellDrafts` 交接草稿，并在跨页
/// 升格与历史回读时完整还原。
@immutable
class PartnerContextAnchor {
  const PartnerContextAnchor({
    required this.kind,
    required this.targetId,
    required this.badgeLabel,
    required this.title,
    this.subtitle,
    this.fallbackSnapshot,
  });

  /// 被引用事项的类别。
  final PartnerContextAnchorKind kind;

  /// 目标实体在对应仓储中的唯一主键（如 `askId`、`planId`、`assignmentId`、`taskId`）。
  final String targetId;

  /// 胶囊与气泡引用头展示用的短类别词（如「待批权限」「待你验收」）。
  final String badgeLabel;

  /// 事项主标题（界面单行截断展示）。
  final String title;

  /// 当前关键状态或副标题摘要（可空）。
  final String? subtitle;

  /// 创建锚点时的轻量兜底文本摘要（目标已归档或离线时的回退上下文，可空）。
  final String? fallbackSnapshot;

  /// 编码为可写入 JSON 的键值表。
  Map<String, Object?> toJson() => <String, Object?>{
        'kind': kind.wireValue,
        'targetId': targetId,
        'badgeLabel': badgeLabel,
        'title': title,
        if (subtitle != null) 'subtitle': subtitle,
        if (fallbackSnapshot != null) 'fallbackSnapshot': fallbackSnapshot,
      };

  /// 从任意解码对象容错还原锚点；缺必填字段或类型非法时返回 null。
  static PartnerContextAnchor? tryFromJson(Object? raw) {
    if (raw is! Map) return null;
    final PartnerContextAnchorKind? kind =
        PartnerContextAnchorKind.tryParse(raw['kind']);
    if (kind == null) return null;

    final String? targetId = _requiredNonEmptyString(raw['targetId']);
    final String? badgeLabel = _requiredNonEmptyString(raw['badgeLabel']);
    final String? title = _requiredNonEmptyString(raw['title']);
    if (targetId == null || badgeLabel == null || title == null) {
      return null;
    }

    final Object? rawSubtitle = raw['subtitle'];
    final String? subtitle = rawSubtitle is String ? rawSubtitle : null;
    final Object? rawFallback = raw['fallbackSnapshot'];
    final String? fallbackSnapshot =
        rawFallback is String ? rawFallback : null;

    return PartnerContextAnchor(
      kind: kind,
      targetId: targetId,
      badgeLabel: badgeLabel,
      title: title,
      subtitle: subtitle,
      fallbackSnapshot: fallbackSnapshot,
    );
  }

  static String? _requiredNonEmptyString(Object? value) {
    if (value is! String) return null;
    final String trimmed = value.trim();
    return trimmed.isEmpty ? null : trimmed;
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is PartnerContextAnchor &&
        other.kind == kind &&
        other.targetId == targetId &&
        other.badgeLabel == badgeLabel &&
        other.title == title &&
        other.subtitle == subtitle &&
        other.fallbackSnapshot == fallbackSnapshot;
  }

  @override
  int get hashCode => Object.hash(
        kind,
        targetId,
        badgeLabel,
        title,
        subtitle,
        fallbackSnapshot,
      );

  @override
  String toString() {
    final StringBuffer buffer = StringBuffer(
      'PartnerContextAnchor('
      'kind: ${kind.wireValue}, '
      'targetId: $targetId, '
      'badgeLabel: $badgeLabel, '
      'title: $title',
    );
    if (subtitle != null) {
      buffer.write(', subtitle: $subtitle');
    }
    if (fallbackSnapshot != null) {
      buffer.write(', fallbackSnapshot: $fallbackSnapshot');
    }
    buffer.write(')');
    return buffer.toString();
  }
}

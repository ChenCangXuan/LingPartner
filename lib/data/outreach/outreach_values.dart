/// 触达的**值类型**（契约 `07` §7.13.2、§7.13.3）。
///
/// ## 为什么这三个类型在 data 层而不在 present 层
///
/// `OutreachStore` 是这两张表的唯一读写口，它要把行读成 `OutreachItem`、
/// 要把 `surface` 串校验成 `OutreachSurface`。如果这些类型留在 present 层，
/// `lib/data/**` 就得 import `lib/present/**`——依赖方向倒过来，
/// 而且是数据层为了迁就展示层的形状去反向依赖，
/// 这正是 `docs/spec/00-总纲.md` §0.4.2 那条唯一硬性方向限制要禁止的事。
///
/// 仲裁逻辑（归并 → 抑制 → 选面）仍在 `lib/present/outreach_arbiter.dart`，
/// 这里只有形状。展示层通过 `export` 继续看到同样的名字，调用点无需改动。
library;

/// 触达 item 类型与优先级（§7.13.2）。
///
/// **`engine_approval` 优先于 `task_reminder`**（v2 显式裁定）：审批与提问是
/// 已发生且被阻塞的执行，等待有 SLA，超时会冻结 Worker 与后续步骤；
/// 任务提醒只是「该做了」，晚几分钟不产生不可逆后果。
enum OutreachKind {
  /// 优先级 4（最高）。Worker 阻塞在审批/提问。
  engineApproval('engine_approval', priority: 4),

  /// 优先级 3。任务提醒。
  taskReminder('task_reminder', priority: 3),

  /// 优先级 2。权限缺失/能力不健康的直达引导。
  systemHealth('system_health', priority: 2),

  /// 优先级 1。Router 主动介入（观察驱动）。
  intervention('intervention', priority: 1);

  const OutreachKind(this.wire, {required this.priority});

  final String wire;
  final int priority;

  static OutreachKind? tryParse(Object? value) {
    if (value is! String) return null;
    for (final OutreachKind k in values) {
      if (k.wire == value) return k;
    }
    return null;
  }
}

/// 一条待发 item。
class OutreachItem {
  const OutreachItem({
    required this.id,
    required this.kind,
    required this.sourceId,
    required this.occurrenceAt,
    required this.firstPendingAt,
    this.expiresAt,
    this.text = '',
  });

  final String id;
  final OutreachKind kind;

  /// 同一任务/同一会话/同一能力项。**归并的第二个键**（与 kind 一起）。
  final String sourceId;

  final DateTime occurrenceAt;
  final DateTime firstPendingAt;
  final DateTime? expiresAt;

  /// 文案由 Router 给（仲裁器不改）。
  final String text;

  /// 归并键。
  String get mergeKey => '${kind.wire}:$sourceId';
}

/// 触达面（§7.13.3 步骤 3）。
enum OutreachSurface {
  /// 1. 悬浮气泡。
  overlayBubble('overlay-bubble'),

  /// 2. 完整页内条。
  fullPageStrip('full-page-strip'),

  /// 3. 唤醒卡（锁屏）。
  wakeCard('wake-card'),

  /// 4. 触达通知。
  outreachNotification('outreach-notification'),

  /// 5. 未读标记。
  unreadBadge('unread-badge');

  const OutreachSurface(this.wire);

  final String wire;
}

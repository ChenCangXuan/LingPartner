/// 回收站页（D110 的界面出口：删掉的记忆去哪儿了，用户看不见）。
///
/// 这一页只做一件事：把 `.trash` 里等着到期删除的条目摆出来——记忆类型、
/// 什么时候进来的、多大、还有几天自动删。
///
/// 三条纪律：
///
/// 1. **不提供还原按钮**：[MemoryTrashService] 根本没有 restore（契约 `09`
///    §9.4.5 只定义了投递与到期清理两条路）。加一个「还原」按钮等于凭空造一条
///    写通道，那是本波之外的事。页面必须用一句话说清这个限制，而不是让用户
///    点进来看见没有按钮自己猜。
/// 2. **到期天数是算出来的，不是猜的**：`movedAt` 是 UTC，[kTrashRetentionDays]
///    是数据层的保留天数；两者相减向上取整。跨时区直接用本地 now 相减会差出
///    一整天，用户会看到「还有 8 天」这种不该出现的数。
/// 3. **不拼异常原文、不拼绝对路径**：根据原路径只展示类型，
///    失败只说「读不到」。
library;

import 'package:flutter/material.dart';

import '../core/extensions/context_extension.dart';
import '../core/theme/app_spacing.dart';
import '../core/theme/partner_token_colors.dart';
import '../core/theme/partner_typography.dart';
import '../core/utils/task_date_utils.dart';
import '../data/memory/memory_path_jail.dart';
import '../data/memory/memory_trash.dart';
import '../devtest/automation_keys.dart';
import '../widgets/common/app_card.dart';
import '../widgets/common/app_empty_state.dart';
import 'backup_page.dart' show backupSizeWord;
import 'memory_display.dart';
import 'partner_page_scaffold.dart';

import 'package:dshpartner/core/theme/app_icons.dart';

/// 还有几天到期（向上取整，已过期返回 0）。
///
/// 提成顶层纯函数：它是本页唯一有算式的展示逻辑，单测直接喂时间，不必 pump。
/// 向上取整而不是截断——剩 1 小时要说「还有 1 天」，说「0 天」等于告诉用户
/// 今天就删，比实际更吓人。
int trashDaysLeft(DateTime movedAt, DateTime now) {
  final DateTime due = movedAt.toUtc().add(
    const Duration(days: kTrashRetentionDays),
  );
  final Duration left = due.difference(now.toUtc());
  if (left <= Duration.zero) return 0;
  return (left.inMilliseconds / Duration.millisecondsPerDay).ceil();
}

class MemoryTrashPage extends StatefulWidget {
  const MemoryTrashPage({
    super.key,
    required this.trash,
    required this.personaKey,
    this.clock,
  });

  /// 回收站通道。由调用方注入（`MemoryTrashService(jail: layer.jail)`），
  /// 本页不自己拼 `.trash` 路径。
  final MemoryTrashService trash;

  final String personaKey;

  /// 时间源（测「还有几天」用）；null 即 DateTime.now。
  final DateTime Function()? clock;

  @override
  State<MemoryTrashPage> createState() => _MemoryTrashPageState();
}

class _MemoryTrashPageState extends State<MemoryTrashPage> {
  bool _readFailed = false;
  List<TrashEntry> _rows = const <TrashEntry>[];

  @override
  void initState() {
    super.initState();
    _reload();
  }

  /// 列举待删条目。[MemoryTrashService.list] 是同步只读方法（根不存在返空表）。
  void _reload() {
    try {
      _rows = widget.trash.list(widget.personaKey);
      _readFailed = false;
    } on Object {
      // 方法自身承诺不抛；这里是第二道保险：读不到就说读不到，不冒充「空的」。
      _rows = const <TrashEntry>[];
      _readFailed = true;
    }
  }

  DateTime _now() => (widget.clock ?? DateTime.now)();

  @override
  Widget build(BuildContext context) {
    return PartnerPageScaffold(
      pageKey: AutomationKeys.partnerMemoryTrashPage,
      title: '回收站',
      body: ListView(
        children: <Widget>[
          if (_rows.isNotEmpty) _intro(context),
          ..._body(context),
        ],
      ),
    );
  }

  List<Widget> _body(BuildContext context) {
    if (_readFailed) {
      return <Widget>[
        AppEmptyState(
          icon: AppIcons.error,
          title: '读不到',
          description: '这次没读出回收站，过一会儿再进来看看',
        ),
      ];
    }
    if (_rows.isEmpty) {
      return <Widget>[
        AppEmptyState(
          icon: AppIcons.checkCircle,
          title: '回收站是空的',
          description: '移入的记忆七天后自动清掉，不能从这里恢复。',
        ),
      ];
    }
    final DateTime now = _now();
    return <Widget>[
      for (final TrashEntry row in _rows)
        Padding(
          padding: const EdgeInsets.only(bottom: AppSpacing.md),
          child: _buildRow(context, row, now),
        ),
    ];
  }

  Widget _buildRow(BuildContext context, TrashEntry row, DateTime now) {
    final PartnerTokenColors tokens = context.tokenColors;
    final int daysLeft = trashDaysLeft(row.movedAt, now);
    final String dueWord = daysLeft == 0 ? '已到期，等待自动清理' : '还有 $daysLeft 天自动删';
    return AppCard(
      nesting: AppCardNesting.leaf,
      inset: AppCardInset.standard,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(
            memoryAreaWord(
              MemoryArea.bySegment(row.originalPath.split('/').first),
            ),
            style: TextStyle(
              fontSize: PartnerTypography.bodyMedium,
              color: tokens.textPrimary,
            ),
          ),
          const SizedBox(height: AppSpacing.xs),
          Text(
            '${backupSizeWord(row.sizeBytes)} · 移入 ${row.movedAt.toLocal().toShortDateTime()}',
            style: TextStyle(
              fontSize: PartnerTypography.bodySmall,
              color: tokens.textSecondary,
            ),
          ),
          const SizedBox(height: AppSpacing.xs),
          Text(
            dueWord,
            style: TextStyle(
              fontSize: PartnerTypography.bodySmall,
              color: tokens.textSecondary,
            ),
          ),
        ],
      ),
    );
  }

  Widget _intro(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    return Padding(
      padding: const EdgeInsets.only(bottom: AppSpacing.lg),
      child: Text(
        '这里仅显示待清理的记忆。移入七天后自动清掉，不能从这里恢复。',
        style: TextStyle(
          fontSize: PartnerTypography.bodySmall,
          height: AppSpacing.textLineHeightRelaxed,
          color: tokens.textSecondary,
        ),
      ),
    );
  }
}

/// 忘掉这件事（D111 的界面出口：`MemoryStore.forget` 此前没有任何用户入口）。
///
/// 这一页做一件事：把当前人格的记忆对象列出来，让用户挑一条彻底忘掉。
///
/// 四条纪律：
///
/// 1. **不弹二次确认**：任务书明文要求点了就执行。这一页本身就是一个需要主动
///    进来、主动挑一条的动作，再叠一层弹窗只是多一次点击，不增加判断。
/// 2. **回执照实说**：`ForgetReport` 分四段（objectRemoved / staleMarked /
///    auditWritten / failedParts），任何一段没做到都要说出来，**不许把部分失败
///    显示成已忘掉**——用户据此判断要不要重试，说错了就是骗他。
/// 3. **不拼路径与英文串**：`failedParts` 里的 `delete:<路径>`、`scan:<异常类型>`
///    一律翻成人话，未识别的项走统一兜底。
/// 4. **没有 id 的对象也列出来**：盘上确实有它，用户有权看见；但隐藏「忘掉」按钮
///    并标注原因——`forget` 只按 front-matter id 精确匹配，点了只会得到
///    `target_not_found`，那是把数据层的事实包装成一次失败交互。
library;

import 'package:flutter/material.dart';

import '../core/extensions/context_extension.dart';
import '../core/partner/partner_copy.dart';
import '../core/theme/app_icons.dart';
import '../core/theme/app_spacing.dart';
import '../core/theme/partner_token_colors.dart';
import '../core/theme/partner_typography.dart';
import '../core/theme/smooth_corner.dart';
import '../core/utils/task_date_utils.dart';
import '../data/memory/memory_path_jail.dart';
import '../data/memory/memory_store.dart';
import '../devtest/automation_keys.dart';
import '../widgets/common/app_button.dart';
import '../widgets/common/app_card.dart';
import '../widgets/common/app_empty_state.dart';
import '../widgets/common/app_loading_state.dart';
import '../widgets/common/rich_markdown/markdown_preview_strip.dart';
import 'memory_display.dart';
import 'partner_page_scaffold.dart';

export 'memory_display.dart' show memoryTypeWord, memoryStatusWord;

/// 一条失败分段的人话。
///
/// `failedParts` 的实际取值见 [ForgetReport.failedParts] 的注释：`target_not_found`、
/// `l0_anchor`、`delete:` 加路径、`stale:` 加路径、`audit`、`index`、
/// `scan:` 加异常类型。**路径与异常类型一律不进这句**——它们既看不懂也漏内容。
String forgetGapWord(String part) {
  if (part == 'audit') return '审计没记上';
  if (part == 'index') return '索引没更新';
  if (part.startsWith('delete:')) return '有一条没删掉';
  if (part.startsWith('stale:')) return '有一条没标成过期';
  if (part.startsWith('scan:')) return '清单没读完';
  // 未识别项（将来数据层加了新分段）走兜底：宁可说「有一项没做成」，
  // 也不把原始英文串或路径甩到界面上。
  return '还有一项没做成';
}

/// 一次遗忘的回执（纯函数，便于单测穷举四种组合）。
///
/// 分档口径：
///
/// - 对象已移入回收站且没有其它缺口：`忘掉了。`
/// - 对象已移入回收站但还有缺口：`记忆删掉了，但还有没做完的：…`
///   （**先承认删掉了，再列缺口**，反过来会让用户以为一条都没删）
/// - 对象没删掉、原因是 L0 锚点：说清「伙伴设定等内容不能忘掉」
/// - 对象没删掉、原因是盘上找不到：说清「已找不到这条记忆」
/// - 其它情况：`没忘掉。` 再列缺口
String forgetReceiptWord(ForgetReport report) {
  final bool anchorBlocked = report.failedParts.contains('l0_anchor');
  final bool notFound = report.failedParts.contains('target_not_found');
  final List<String> gaps = <String>[
    for (final String part in report.failedParts)
      if (part != 'l0_anchor' && part != 'target_not_found')
        forgetGapWord(part),
  ];

  final StringBuffer out = StringBuffer();
  if (report.objectRemoved) {
    out.write(gaps.isEmpty ? '忘掉了。' : '记忆删掉了，但还有没做完的：');
  } else if (anchorBlocked) {
    out.write('这项内容由伙伴维护，不能在这里删除。');
  } else if (notFound) {
    out.write('没忘掉，找不到这条记忆了。');
  } else {
    out.write('没忘掉。');
  }
  if (gaps.isNotEmpty) {
    out.write(gaps.join('；'));
    out.write('。');
  }
  if (report.staleMarked > 0) {
    out.write('另外 ${report.staleMarked} 条提到它的记忆条目已标成过期。');
  }
  if (!report.auditWritten && !report.failedParts.contains('audit')) {
    // auditWritten 为假却不在 failedParts 里，只可能是数据层将来改了实现；
    // 照实说一句，不让「审计没落地」被静默吞掉。
    out.write('这次没有留下审计记录。');
  }
  return out.toString();
}

class MemoryForgetPage extends StatefulWidget {
  const MemoryForgetPage({
    super.key,
    required this.store,
    required this.personaKey,
  });

  final MemoryStore store;
  final String personaKey;

  @override
  State<MemoryForgetPage> createState() => _MemoryForgetPageState();
}

class _MemoryForgetPageState extends State<MemoryForgetPage> {
  bool _loading = true;
  bool _readFailed = false;
  List<MemoryObjectBrief> _rows = const <MemoryObjectBrief>[];
  String? _busyPath;
  String? _word;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    List<MemoryObjectBrief> rows = const <MemoryObjectBrief>[];
    bool failed = false;
    try {
      rows = await widget.store.listObjects(widget.personaKey);
    } on Object {
      // 方法自身承诺不抛（坏文件单条跳过）；第二道保险：读不到不冒充「没有」。
      failed = true;
    }
    if (!mounted) return;
    setState(() {
      _loading = false;
      _readFailed = failed;
      _rows = [
        ...rows.where((row) => !_protected(row)),
        ...rows.where(_protected),
      ];
    });
  }

  // 与 MemoryForgetOps 保护的三个根文件一致，避免执行必然失败的遗忘。
  bool _protected(MemoryObjectBrief row) =>
      MemoryArea.bySegment(row.relativePath)?.isFile ?? false;

  /// 直接忘掉，不弹二次确认（任务书 G7-3 的硬约束）。
  Future<void> _forget(MemoryObjectBrief row) async {
    if (_busyPath != null || row.objectId.isEmpty || _protected(row)) return;
    setState(() {
      _busyPath = row.relativePath;
      _word = null;
    });
    String word;
    try {
      final ForgetReport report = await widget.store.forget(
        personaKey: widget.personaKey,
        objectId: row.objectId,
        requestedBy: 'user',
      );
      word = forgetReceiptWord(report);
    } on Object {
      // forget 内部各步自行兜底，走到这里说明整轮抛了：照实说没做成。
      word = '没忘掉：这一轮没跑起来。';
    }
    if (!mounted) return;
    setState(() {
      _busyPath = null;
      _word = word;
    });
    // 无论成败都重读：清单以盘上现状为准（引用方可能刚被标成过期）。
    await _load();
  }

  @override
  Widget build(BuildContext context) {
    return PartnerPageScaffold(
      pageKey: AutomationKeys.partnerMemoryForgetPage,
      title: '忘掉这件事',
      body: _loading
          ? const Center(child: AppLoadingState(message: '正在读记忆'))
          : ListView(
              children: <Widget>[
                _intro(context),
                if (_word != null) _wordText(context, _word!),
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
          description: '这次没读出记忆清单，过一会儿再进来看看',
        ),
      ];
    }
    if (_rows.isEmpty) {
      return <Widget>[
        AppEmptyState(
          icon: AppIcons.checkCircle,
          title: '还没有可忘掉的记忆',
          description: '${PartnerCopy.pronoun}还没记住什么，暂时没有能从这里去掉的东西',
        ),
      ];
    }
    return <Widget>[
      for (final MemoryObjectBrief row in _rows)
        Padding(
          padding: const EdgeInsets.only(bottom: AppSpacing.md),
          child: _buildRow(context, row),
        ),
    ];
  }

  Widget _buildRow(BuildContext context, MemoryObjectBrief row) {
    final PartnerTokenColors tokens = context.tokenColors;
    final bool busy = _busyPath != null;
    if (_protected(row)) {
      final name = memoryAreaWord(MemoryArea.bySegment(row.relativePath));
      return Text(
        '$name · 不能在这里删除',
        style: TextStyle(
          color: tokens.textSecondary,
          fontSize: PartnerTypography.bodySmall,
        ),
      );
    }
    final raw = row.summary.trim();
    final summary = raw == row.objectId || raw == row.relativePath
        ? ''
        : stripMarkdownForPreview(raw);
    final title = summary.isEmpty ? '未命名的${memoryTypeWord(row.type)}' : summary;
    final updated = row.updatedAt?.toLocal().toShortDateTime();
    return AppCard(
      nesting: AppCardNesting.level1,
      inset: AppCardInset.standard,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(
            title,
            style: PartnerTypography.cardTitle(
              tokens,
              size: PartnerTypography.bodyMedium,
            ),
          ),
          const SizedBox(height: AppSpacing.xs),
          Text(
            [
              memoryTypeWord(row.type),
              memoryStatusWord(row.status),
              ?updated,
            ].join(' · '),
            style: TextStyle(
              color: tokens.textSecondary,
              fontSize: PartnerTypography.uiSmall,
            ),
          ),
          const SizedBox(height: AppSpacing.md),
          if (row.objectId.isNotEmpty)
            AppButton(
              key: ValueKey<String>(
                '${AutomationKeys.partnerMemoryForgetRowPrefix}'
                '${row.relativePath}',
              ),
              label: _busyPath == row.relativePath ? '正在忘掉' : '忘掉',
              variant: AppButtonVariant.neutralText,
              size: AppButtonSize.small,
              onPressed: busy ? null : () => _forget(row),
            )
          else
            Text(
              '这条记忆的信息不完整，暂时无法删除',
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
    return Container(
      margin: const EdgeInsets.only(bottom: AppSpacing.lg),
      padding: const EdgeInsets.all(AppSpacing.md),
      decoration: smoothDecoration(
        color: tokens.primaryTint1,
        radius: context.shape.listItemRadius,
        borderColor: tokens.dividerLine,
        borderWidth: AppSpacing.dividerWidth,
      ),
      child: Text(
        '点「忘掉」会立即将这条记忆移入回收站，无法从回收站恢复。提到它的其他记忆会标为过期。',
        style: TextStyle(
          fontSize: PartnerTypography.bodySmall,
          height: AppSpacing.textLineHeightRelaxed,
          color: tokens.textSecondary,
        ),
      ),
    );
  }

  Widget _wordText(BuildContext context, String word) {
    final PartnerTokenColors tokens = context.tokenColors;
    return Container(
      margin: const EdgeInsets.only(bottom: AppSpacing.md),
      padding: const EdgeInsets.all(AppSpacing.md),
      decoration: smoothDecoration(
        color: tokens.primaryTint1,
        radius: context.shape.listItemRadius,
        borderColor: tokens.dividerLine,
        borderWidth: AppSpacing.dividerWidth,
      ),
      child: Text(
        word,
        style: TextStyle(
          fontSize: PartnerTypography.bodySmall,
          color: tokens.textPrimary,
        ),
      ),
    );
  }
}

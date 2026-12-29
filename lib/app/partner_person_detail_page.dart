/// 人物详情页（M5c-1 W4；V1.6-W3 改为解析来源对话标签并去重）。
///
/// 只读：三块按序——人物头、已知事实、首次与最近提及。
/// 没有编辑入口，也没有「加进常驻摘要」这类开关。
///
/// 关系词表只在 `partner_fingerprint_page.dart` 一处，本页
/// 只接收调用方算好的 `relationWord`，不自己再写一份映射。
library;

import 'dart:async';

import 'package:drift/drift.dart' show TableUpdate, TableUpdateQuery;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show Clipboard, ClipboardData;

import '../core/extensions/context_extension.dart';
import '../core/partner/companion_profile.dart';
import '../core/theme/app_spacing.dart';
import '../core/theme/partner_token_colors.dart';
import '../core/theme/partner_typography.dart';
import '../data/db/databases.dart';
import '../data/memory/memory_store.dart';
import '../data/memory/person_table.dart';
import '../data/partner_data_layer.dart';
import '../devtest/automation_keys.dart';
import '../widgets/common/app_center_dialog.dart';
import '../widgets/common/app_confirm_dialog.dart';
import '../widgets/common/app_overflow_menu.dart';
import '../widgets/common/app_toast.dart';
import '../widgets/common/partner_surface.dart';
import 'partner_page_scaffold.dart';
import 'runtime/app_runtime_container.dart';
import 'settings/settings_rows.dart';

import 'package:dshpartner/core/theme/app_icons.dart';
/// 事实种类的人话（宠物 / 地点 / 联系方式 / 普通事实）。
String personFactKindWord(String kind) {
  switch (kind) {
    case 'pet':
      return '宠物';
    case 'place':
      return '地点';
    case 'contact':
      return '联系方式';
    default:
      return '事实';
  }
}

/// 本地时刻的短格式（`2026-11-10 12:00`）。
String formatLocalMinute(DateTime moment) {
  final DateTime local = moment.toLocal();
  String two(int value) => value < 10 ? '0$value' : '$value';
  return '${local.year}-${two(local.month)}-${two(local.day)} '
      '${two(local.hour)}:${two(local.minute)}';
}

/// 从本地时间格式化日期（`2026-11-10`）。
String _formatLocalDate(DateTime moment) {
  final DateTime local = moment.toLocal();
  String two(int value) => value < 10 ? '0$value' : '$value';
  return '${local.year}-${two(local.month)}-${two(local.day)}';
}

String _personMergeFailureWord(String reason) {
  switch (reason) {
    case PersonWriteResult.reasonNotFound:
      return '这条记录已经不在表里了';
    case PersonWriteResult.reasonMergeTargetMissing:
      return '目标人物不在表里或已被合并';
    case PersonWriteResult.reasonMergeSelf:
      return '不能合并到自己';
    case PersonWriteResult.reasonAlreadyMerged:
      return '这条已经合并过了';
    case PersonWriteResult.reasonBadArgument:
      return '没合并成：参数不对';
    default:
      return '没合并成，请稍后再试';
  }
}

String _personRetractFailureWord(String reason) {
  switch (reason) {
    case PersonWriteResult.reasonNotFound:
      return '这条记录已经不在表里了';
    case PersonWriteResult.reasonAlreadyRetracted:
      return '这条已经撤销过了';
    case PersonWriteResult.reasonAlreadyMerged:
      return '这条已经合并过了';
    default:
      return '没撤销成，请稍后再试';
  }
}

Future<bool> showPersonMergeDialog({
  required BuildContext context,
  required PersonTable table,
  required String personaKey,
  required PersonRow source,
}) async {
  final List<PersonRow> all = await table.list(personaKey, limit: 200);
  final List<PersonRow> targets = all
      .where((PersonRow row) => row.id != source.id && row.status == 'active')
      .toList(growable: false);
  if (!context.mounted) return false;
  if (targets.isEmpty) {
    AppToast.show(context, message: '没有可以合并进去的人物');
    return false;
  }
  final target = await AppCenterDialog.showWithTitle<PersonRow>(
    context,
    title: '合并到另一个人',
    maxHeightFraction: AppCenterDialog.heightTall,
    child: Builder(
      builder: (dialog) => Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            '将「${source.name}」的已知事实合并到谁的记录中？',
            style: dialog.textTheme.bodySmall?.copyWith(
              color: dialog.tokenColors.textSecondary,
            ),
          ),
          const SizedBox(height: AppSpacing.sm),
          for (final row in targets)
            PartnerActionRow(
              key: ValueKey<String>(
                '${AutomationKeys.partnerPersonRowPrefix}merge-${row.id}',
              ),
              icon: AppIcons.user,
              title: row.name,
              onTap: () => Navigator.of(dialog).pop(row),
            ),
        ],
      ),
    ),
  );
  if (target == null || !context.mounted) return false;
  final bool? confirmed = await AppConfirmDialog.show(
    context,
    title: '合并人物',
    content: '${source.name} 会并进 ${target.name}，两边的已知事实会合到一起。',
    confirmLabel: '合并',
    destructive: true,
    irreversible: true,
    rootKey: AutomationKeys.partnerPersonMergeConfirm,
  );
  if (confirmed != true || !context.mounted) return false;
  final PersonWriteResult result = await table.merge(
    personaKey,
    source.id,
    target.id,
    reason: 'user',
  );
  if (!context.mounted) return false;
  if (result.ok) {
    AppToast.show(context, message: '已合并进 ${target.name}');
    return true;
  }
  AppToast.show(
    context,
    message: _personMergeFailureWord(result.reason),
    type: ToastType.error,
  );
  return false;
}

Future<bool> showPersonRetractDialog({
  required BuildContext context,
  required PersonTable table,
  required String personaKey,
  required PersonRow row,
}) async {
  final bool? confirmed = await AppConfirmDialog.show(
    context,
    title: '撤销人物',
    content: '撤销后 ${row.name} 会从人物表里消失，已经写下的记忆不受影响。',
    confirmLabel: '撤销',
    destructive: true,
    irreversible: true,
    rootKey: AutomationKeys.partnerPersonRetractConfirm,
  );
  if (confirmed != true || !context.mounted) return false;
  final PersonWriteResult result = await table.retract(
    personaKey,
    row.id,
    reason: 'user',
  );
  if (!context.mounted) return false;
  if (result.ok) {
    AppToast.show(context, message: '已撤销');
    return true;
  }
  AppToast.show(
    context,
    message: _personRetractFailureWord(result.reason),
    type: ToastType.error,
  );
  return false;
}

class PartnerPersonDetailPage extends StatefulWidget {
  const PartnerPersonDetailPage({
    super.key,
    required this.row,
    required this.relationWord,
    this.memoryStore,
    this.personaKey,
    this.personTable,
  });

  final PersonRow row;

  /// 关系词（由指纹页的关系词表算出，本页不再映射一次）。
  final String relationWord;

  /// 记忆读取源（可选；缺省从运行时容器数据层获取，用于解析来源对话标题）。
  final MemoryStore? memoryStore;

  /// 人格标识（可选；缺省从当前活跃伙伴解析）。
  final String? personaKey;

  /// 人物读取源（可选；缺省从运行时容器的数据层取）。
  ///
  /// 详情页展示的是进入时的行快照，人物表在别处更新后必须自己重取，
  /// 因此这条缝同时决定 tableUpdates 订阅落在哪个库上。
  final PersonTable? personTable;

  @override
  State<PartnerPersonDetailPage> createState() =>
      _PartnerPersonDetailPageState();
}

class _PartnerPersonDetailPageState extends State<PartnerPersonDetailPage> {
  static const String _fallbackSourceLabel = '过往对话记录';

  Map<String, String> _episodeLabels = const <String, String>{};
  late PersonRow _row;
  PersonTable? _table;
  String? _resolvedPersonaKey;
  StreamSubscription<Set<TableUpdate>>? _personsSubscription;
  Timer? _personsDebounce;
  bool _disposed = false;

  @override
  void initState() {
    super.initState();
    _row = widget.row;
    _resolveTableAndPersonaKey();
    _subscribeToPersonUpdates();
    unawaited(_resolveEpisodes());
  }

  @override
  void didUpdateWidget(covariant PartnerPersonDetailPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.row != oldWidget.row) {
      _row = widget.row;
    }
  }

  void _resolveTableAndPersonaKey() {
    final PartnerDataLayer? layer =
        AppRuntimeContainer.instance.partnerDataLayer;
    _table =
        widget.personTable ??
        (layer == null
            ? null
            : PersonTable(partnerDatabase: layer.partnerDatabase));
    _resolvedPersonaKey = widget.personaKey;
    if (_resolvedPersonaKey == null &&
        layer != null &&
        layer.personaKeys.isNotEmpty) {
      _resolvedPersonaKey =
          CompanionProfileStore.resolveActiveKey(layer.personaKeys) ??
          layer.personaKeys.first;
    }
  }

  /// 订阅人物库的 tableUpdates，200ms 窗口把同一次写入的多行更新合成一次重取。
  void _subscribeToPersonUpdates() {
    final PersonTable? table = _table;
    final String? key = _resolvedPersonaKey;
    if (table == null || key == null) return;
    final PartnerDatabase db = table.partnerDatabase;
    _personsSubscription = db
        .tableUpdates(TableUpdateQuery.onTable(db.personRelations))
        .listen((_) {
          _personsDebounce?.cancel();
          _personsDebounce = Timer(const Duration(milliseconds: 200), () {
            if (_disposed) return;
            unawaited(_refreshRow());
          });
        });
  }

  Future<void> _refreshRow() async {
    final PersonTable? table = _table;
    final String? key = _resolvedPersonaKey;
    if (table == null || key == null) return;
    try {
      final PersonRow? row = await table.byId(key, _row.id);
      if (row == null || _disposed) return;
      setState(() => _row = row);
    } on Object {
      // 重取失败时保留已显示的快照，不让一次读失败把整页变成空白。
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _personsDebounce?.cancel();
    _personsSubscription?.cancel();
    super.dispose();
  }

  Future<void> _resolveEpisodes() async {
    final PartnerDataLayer? layer =
        AppRuntimeContainer.instance.partnerDataLayer;
    final MemoryStore? store = widget.memoryStore ?? layer?.memoryStore;
    String? key = widget.personaKey;
    if (key == null && layer != null && layer.personaKeys.isNotEmpty) {
      key =
          CompanionProfileStore.resolveActiveKey(layer.personaKeys) ??
          layer.personaKeys.first;
    }
    if (store == null || key == null) return;
    try {
      final List<MemoryObjectBrief> items = await store.listObjects(key);
      final Map<String, String> resolved = <String, String>{};
      for (final MemoryObjectBrief item in items) {
        if (item.objectId.isEmpty) continue;
        final String? dateStr = item.updatedAt == null
            ? null
            : _formatLocalDate(item.updatedAt!);
        final String summary = item.summary.trim();
        if (summary.isNotEmpty) {
          resolved[item.objectId] = dateStr == null
              ? summary
              : '$dateStr · $summary';
        } else if (dateStr != null) {
          resolved[item.objectId] = '$dateStr 的对话';
        }
      }
      if (!mounted || resolved.isEmpty) return;
      setState(() => _episodeLabels = resolved);
    } on Object {
      // 解析失败静默保持兜底中文标签，不向用户展示原始内部编号。
    }
  }

  String _labelForEpisode(String id) {
    final String? label = _episodeLabels[id];
    if (label != null && label.trim().isNotEmpty) return label;
    return _fallbackSourceLabel;
  }

  Future<void> _copyBody() async {
    final StringBuffer buf = StringBuffer()
      ..writeln(_row.name)
      ..writeln('${widget.relationWord} · 提过 ${_row.mentionCount} 次');
    if (_row.facts.isNotEmpty) {
      buf.writeln();
      for (final PersonFact fact in _row.facts) {
        buf.writeln('- ${personFactKindWord(fact.kind)}：${fact.value}');
      }
    }
    buf
      ..writeln()
      ..writeln('最近提及：${formatLocalMinute(_row.lastSeen)}');
    await Clipboard.setData(ClipboardData(text: buf.toString().trim()));
    if (!mounted) return;
    AppToast.show(context, message: '已复制正文', type: ToastType.success);
  }

  @override
  Widget build(BuildContext context) {
    return PartnerPageScaffold(
      pageKey: AutomationKeys.partnerPersonDetail,
      title: '人物',
      menuItems: <AppOverflowMenuItem>[
        AppOverflowMenuItem(
          icon: AppIcons.copy,
          label: '复制正文',
          onTap: () => unawaited(_copyBody()),
        ),
        AppOverflowMenuItem(
          icon: AppIcons.gitBranch,
          label: '合并到另一个人',
          onTap: () async {
            final PersonTable? table = _table;
            final String? key = _resolvedPersonaKey;
            final PersonRow row = _row;
            if (table == null || key == null) {
              AppToast.show(context, message: '数据层还没就绪');
              return;
            }
            if (row.status != 'active') {
              AppToast.show(context, message: '这条记录已经不在表里了');
              return;
            }
            final bool done = await showPersonMergeDialog(
              context: context,
              table: table,
              personaKey: key,
              source: row,
            );
            if (done && context.mounted) Navigator.pop(context, true);
          },
        ),
        AppOverflowMenuItem(
          icon: AppIcons.undo,
          label: '撤销这条记录',
          isDestructive: true,
          onTap: () async {
            final PersonTable? table = _table;
            final String? key = _resolvedPersonaKey;
            final PersonRow row = _row;
            if (table == null || key == null) {
              AppToast.show(context, message: '数据层还没就绪');
              return;
            }
            if (row.status != 'active') {
              AppToast.show(context, message: '这条记录已经不在表里了');
              return;
            }
            final bool done = await showPersonRetractDialog(
              context: context,
              table: table,
              personaKey: key,
              row: row,
            );
            if (done && context.mounted) Navigator.pop(context, true);
          },
        ),
      ],
      body: ListView(
        padding: const EdgeInsets.only(bottom: AppSpacing.lg),
        children: <Widget>[
          _buildHeader(context),
          _buildFacts(context),
          _buildFirstSeen(context),
          _buildLastSeen(context),
        ],
      ),
    );
  }

  Widget _buildHeader(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    return Padding(
      padding: const EdgeInsets.only(bottom: AppSpacing.xl),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(
            _row.name,
            style: TextStyle(
              fontSize: PartnerTypography.h2,
              color: tokens.textPrimary,
            ),
          ),
          const SizedBox(height: AppSpacing.xs),
          Text(
            '${widget.relationWord} · 提过 ${_row.mentionCount} 次',
            style: TextStyle(
              fontSize: PartnerTypography.bodySmall,
              color: tokens.textSecondary,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildFacts(BuildContext context) {
    final List<PersonFact> facts = _row.facts;
    return SettingsCard(
      key: AutomationKeys.partnerPersonFactBlock,
      title: '已知事实',
      rows: facts.isEmpty
          ? const <Widget>[_BlockNote('还没有记下具体的事')]
          : <Widget>[
              for (int i = 0; i < facts.length; i++)
                _FactRow(
                  key: ValueKey<String>(
                    '${AutomationKeys.partnerPersonFactPrefix}$i',
                  ),
                  fact: facts[i],
                  sourceLabel: _labelForEpisode(facts[i].source),
                ),
            ],
    );
  }

  Widget _buildFirstSeen(BuildContext context) {
    return SettingsCard(
      title: '首次提及',
      rows: <Widget>[
        SettingsInfoRowStacked(
          label: '来源对话',
          value: _labelForEpisode(_row.firstSeen),
        ),
        const _BlockNote('首次提及记录于该段对话'),
      ],
    );
  }

  Widget _buildLastSeen(BuildContext context) {
    return SettingsCard(
      title: '最近提及',
      rows: <Widget>[
        SettingsInfoRow(label: '最近提及', value: formatLocalMinute(_row.lastSeen)),
      ],
    );
  }
}

class _FactRow extends StatelessWidget {
  const _FactRow({super.key, required this.fact, required this.sourceLabel});

  final PersonFact fact;
  final String sourceLabel;

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    return Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.lg,
        vertical: AppSpacing.md,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          // 行内标签降一档墨色、值留正文墨色（契约 08 §8.12b.3）：标签是
          // 导航线索、值是内容，同墨色时层级只能靠冒号位置。
          Text.rich(
            TextSpan(
              children: <InlineSpan>[
                TextSpan(
                  text: '${personFactKindWord(fact.kind)}：',
                  style: TextStyle(
                    fontSize: PartnerTypography.bodyMedium,
                    color: tokens.textSecondary,
                  ),
                ),
                TextSpan(
                  text: fact.value,
                  style: TextStyle(
                    fontSize: PartnerTypography.bodyMedium,
                    color: tokens.textPrimary,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: AppSpacing.half),
          Text(
            '来源：$sourceLabel',
            style: TextStyle(
              fontSize: PartnerTypography.caption,
              color: tokens.textTertiary,
            ),
          ),
        ],
      ),
    );
  }
}

class _BlockNote extends StatelessWidget {
  const _BlockNote(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    return Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.lg,
        vertical: AppSpacing.md,
      ),
      child: Text(
        text,
        style: TextStyle(
          fontSize: PartnerTypography.bodySmall,
          color: tokens.textTertiary,
        ),
      ),
    );
  }
}

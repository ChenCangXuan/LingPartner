/// 本机备份与按日期恢复。恢复必须先确认，交由调度器执行校验和回滚。
/// 不把内部路径、异常原文或备份方式的枚举值展示给用户。
library;

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../core/config/app_edition.dart';
import '../core/extensions/context_extension.dart';
import '../core/theme/app_spacing.dart';
import '../core/theme/partner_token_colors.dart';
import '../core/theme/partner_typography.dart';
import '../data/backup/backup_service.dart';
import '../devtest/automation_keys.dart';
import '../present/backup_scheduler.dart';
import '../widgets/common/app_button.dart';
import '../widgets/common/app_card.dart';
import '../widgets/common/app_confirm_dialog.dart';
import '../widgets/common/app_empty_state.dart';
import 'partner_page_scaffold.dart';

import 'package:dshpartner/core/theme/app_icons.dart';

/// 一份备份的字节数人话（口径与文件库详情页一致：B / KB / MB）。
///
/// 提成顶层纯函数而不是页面私有方法：它是本页唯一有算式的展示逻辑，
/// 单测可以直接喂数字，不必 pump 整页。
String backupSizeWord(int bytes) {
  if (bytes < 0) return '大小读不到';
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) {
    return '${(bytes / 1024).toStringAsFixed(1)} KB';
  }
  return '${(bytes / 1024 / 1024).toStringAsFixed(1)} MB';
}

/// SQLite 快照方式的人话。
///
/// 四档都有确定文案：`none` 是「这一轮确实没有库要备」（manifest 里明确写下
/// 的结论），`unknown` 是「没读出来」（缺字段或类型不对），两者不能合并——
/// 把读不出说成「没有库」，就是拿缺数据编一个让人安心的答案。
/// 未识别的串（将来加了新方式）走兜底，**不把枚举名甩给用户**。
String backupSqliteModeWord(String mode) {
  return switch (mode) {
    'vacuum_into' => '完整数据备份',
    'sql_dump' => '文本格式备份',
    'none' => '这次没有数据库要备份',
    'unknown' => '备份方式未知',
    _ => '数据库的备份方式不明',
  };
}

/// 同日覆盖提示。
///
/// [BackupService.runOnce] 在同一天是**先删后建**：再点一次不会多出一份，
/// 而是把当天那份换成新的。页面必须把这件事说出来，否则用户按「备份」的
/// 常理想象是「多一份」，行为与预期相反时没人会去翻日志。
///
/// 提成顶层常量而不是页面私有串：单测要逐字断言这句话，改字必须让用例红。
const String kBackupSameDayOverwriteNote = '同一天只留最新一份，再备一次会覆盖当天的。';

class BackupPage extends StatefulWidget {
  const BackupPage({
    super.key,
    required this.scheduler,
    this.personal = AppEdition.personal,
  });

  /// Build-time default. The export itself checks the installed edition too.
  final bool personal;

  /// 备份调度器；null 即「这次启动没把备份挂上」（生产上 [BackupScheduler.shared]
  /// 为 null 时就是这样）。这一态要如实显示，不是置灰了事——用户必须知道
  /// 「不是没有备份，而是备份根本没在跑」。
  final BackupScheduler? scheduler;

  @override
  State<BackupPage> createState() => _BackupPageState();
}

class _BackupPageState extends State<BackupPage> {
  bool _readFailed = false;
  List<BackupSummary> _rows = const <BackupSummary>[];
  bool _busy = false;
  String? _restoringDate;
  String? _word;

  @override
  void initState() {
    super.initState();
    _reload();
  }

  /// 列举盘上已有备份。**同步**方法（[BackupService.listExisting] 只读目录），
  /// 所以这里不需要 loading 态：进来就是最终画面。
  void _reload() {
    final BackupScheduler? scheduler = widget.scheduler;
    if (scheduler == null) {
      _readFailed = false;
      _rows = const <BackupSummary>[];
      return;
    }
    try {
      _rows = scheduler.listExisting();
      _readFailed = false;
    } on Object {
      // 方法自身承诺不抛（坏目录整目录跳过）；这里是第二道保险：
      // 读不到就当没读出来，不冒充「还没有备份」。
      _rows = const <BackupSummary>[];
      _readFailed = true;
    }
  }

  Future<void> _exportToComputer() async {
    final scheduler = widget.scheduler;
    if (!AppEdition.personal ||
        !Platform.isAndroid ||
        scheduler == null ||
        scheduler.isRunning ||
        _busy) {
      return;
    }
    final approved = await AppConfirmDialog.show(
      context,
      title: '准备电脑迁移副本？',
      content: '本机将生成可通过 USB 读取的副本，含对话、记忆、笔记、待办和资料原件。只连接可信电脑。副本不会上传，手机原数据保持不变。',
      confirmLabel: '生成副本',
      cancelLabel: '取消',
    );
    if (!mounted || approved != true) return;
    setState(() {
      _busy = true;
      _word = '正在准备迁移副本…';
    });
    try {
      final external = await getExternalStorageDirectory();
      if (external == null) throw StateError('no-storage');
      final result = await BackupService(filesDir: scheduler.filesDir)
          .exportOwnerCopy(
            Directory(p.join(external.path, 'LingPartnerTransfer')),
          );
      if (mounted) {
        setState(
          () => _word =
              '已准备 ${result.databases} 个数据库，共 ${result.files} 个文件。通过 USB 取走后请清理副本。',
        );
      }
    } catch (_) {
      if (mounted) setState(() => _word = '未能创建完整副本，请检查手机可用空间后重试。');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _runNow() async {
    final BackupScheduler? scheduler = widget.scheduler;
    if (scheduler == null || _busy) return;
    if (scheduler.isRunning) {
      // 上一轮还在跑：这一轮直接让路，别让用户以为点了没反应。
      setState(() {
        _restoringDate = null;
        _word = '正在备份，请稍后再试';
      });
      return;
    }
    setState(() {
      _busy = true;
      _restoringDate = null;
      _word = null;
    });
    BackupResult? result;
    try {
      result = await scheduler.runNow();
    } on Object {
      // runNow 内部已兜底（失败只记日志、返回 null）；这里再兜一层，页面不崩。
      result = null;
    }
    if (!mounted) return;
    setState(() {
      _busy = false;
      _reload();
      _word = result != null
          ? '已备好：${result.fileCount} 个文件、${result.dbCount} 个库'
          : (scheduler.isRunning
                ? '上一轮还在跑，等它跑完再点'
                : '这次没备成：前置条件没满足或中途出错，原因记在日志里');
    });
  }

  @override
  Widget build(BuildContext context) {
    return PartnerPageScaffold(
      pageKey: AutomationKeys.partnerBackupPage,
      title: '备份',
      body: ListView(
        children: <Widget>[
          if (widget.scheduler != null) _intro(context),
          if (_rows.isNotEmpty || _readFailed) _overwriteNote(context),
          _runButton(context),
          if (widget.personal && widget.scheduler != null)
            Align(
              alignment: AlignmentDirectional.centerStart,
              child: AppButton(
                icon: AppIcons.partnerComputer,
                variant: AppButtonVariant.neutralText,
                label: '通过 USB 迁移到电脑',
                onPressed: _busy ? null : _exportToComputer,
              ),
            ),
          if (_word != null && _restoringDate == null)
            _wordText(context, _word!),
          const SizedBox(height: AppSpacing.lg),
          ..._body(context),
        ],
      ),
    );
  }

  List<Widget> _body(BuildContext context) {
    if (widget.scheduler == null) {
      return <Widget>[
        AppEmptyState(
          icon: AppIcons.archive,
          title: '自动备份暂未就绪',
          description: '本地自动备份服务尚未启动，暂时无法查看备份记录',
        ),
      ];
    }
    if (_readFailed) {
      return <Widget>[
        AppEmptyState(
          icon: AppIcons.error,
          title: '读不到',
          description: '这次没读出备份目录，过一会儿再进来看看',
        ),
      ];
    }
    if (_rows.isEmpty) {
      return <Widget>[
        AppEmptyState(
          icon: AppIcons.checkCircle,
          title: '还没有备份',
          description: '备份完成后，可以在这里按日期恢复。',
        ),
      ];
    }
    return <Widget>[
      Text(
        '历史备份',
        style: PartnerTypography.sectionTitleOf(
          context.tokenColors,
          size: PartnerTypography.bodyMedium,
          color: context.tokenColors.textPrimary,
        ),
      ),
      const SizedBox(height: AppSpacing.xs),
      _windowLine(context),
      for (final BackupSummary row in _rows) ...[
        Padding(
          padding: const EdgeInsets.only(bottom: AppSpacing.md),
          child: _buildRow(context, row),
        ),
        if (_restoringDate == row.date && _word != null)
          _wordText(context, _word!),
      ],
    ];
  }

  /// 按日期滚动保留最近若干份，日期可能不连续。
  Widget _windowLine(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final String oldest = _rows.last.date;
    return Padding(
      padding: const EdgeInsets.only(bottom: AppSpacing.md),
      child: Text(
        '保留最近 $kBackupRetentionDays 份 · 现在有 ${_rows.length} 份 · '
        '最旧的是 $oldest',
        style: TextStyle(
          fontSize: PartnerTypography.bodySmall,
          color: tokens.textSecondary,
        ),
      ),
    );
  }

  /// 同日覆盖提示：有备份或无法读出清单时出现（空态说的是另一件事，别混在一起）。
  Widget _overwriteNote(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    return Padding(
      padding: const EdgeInsets.only(bottom: AppSpacing.md),
      child: Text(
        kBackupSameDayOverwriteNote,
        style: TextStyle(
          fontSize: PartnerTypography.bodySmall,
          color: tokens.textSecondary,
        ),
      ),
    );
  }

  Future<void> _restore(BackupSummary row) async {
    final BackupScheduler? scheduler = widget.scheduler;
    if (scheduler == null || _busy) return;
    final bool? confirmed = await AppConfirmDialog.show(
      context,
      title: '恢复 ${row.date} 的备份？',
      content: '将用这份备份覆盖本机对应的记忆、画像和其他数据。恢复前会自动保存当前数据的副本。',
      confirmLabel: '确认恢复',
      cancelLabel: '取消',
    );
    if (confirmed != true || !mounted) return;
    setState(() {
      _busy = true;
      _restoringDate = row.date;
      _word = null;
    });
    final BackupRestoreResult res = await scheduler.restoreFromDate(row.date);
    if (!mounted) return;
    setState(() {
      _busy = false;
      _word = res.message;
    });
  }

  Widget _buildRow(BuildContext context, BackupSummary row) {
    final PartnerTokenColors tokens = context.tokenColors;
    return AppCard(
      nesting: AppCardNesting.leaf,
      inset: AppCardInset.standard,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: <Widget>[
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  row.date,
                  style: TextStyle(
                    fontSize: PartnerTypography.bodyMedium,
                    color: tokens.textPrimary,
                  ),
                ),
                const SizedBox(height: AppSpacing.xs),
                Text(
                  '${row.fileCount} 个文件 · ${row.dbCount} 个库 · '
                  '${backupSizeWord(row.sizeBytes)}',
                  style: TextStyle(
                    fontSize: PartnerTypography.bodySmall,
                    color: tokens.textSecondary,
                  ),
                ),
                const SizedBox(height: AppSpacing.xs),
                Text(
                  backupSqliteModeWord(row.sqliteMode),
                  style: TextStyle(
                    fontSize: PartnerTypography.bodySmall,
                    color: tokens.textSecondary,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: AppSpacing.sm),
          AppButton(
            label: _busy && _restoringDate == row.date ? '恢复中' : '恢复',
            variant: AppButtonVariant.neutralText,
            onPressed: _busy ? null : () => _restore(row),
          ),
        ],
      ),
    );
  }

  Widget _runButton(BuildContext context) {
    final bool ready = widget.scheduler != null && !_busy;
    return AppButton(
      key: AutomationKeys.partnerBackupRunNow,
      label: _busy && _restoringDate == null ? '正在备份' : '现在备份一次',
      width: AppButtonWidth.fill,
      onPressed: ready ? _runNow : null,
    );
  }

  Widget _intro(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    return Padding(
      padding: const EdgeInsets.only(bottom: AppSpacing.sm),
      child: Text(
        '每天自动备份一次本机记忆与数据。',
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
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: AppSpacing.md),
      child: Text(
        word,
        style: TextStyle(
          fontSize: PartnerTypography.bodySmall,
          color: tokens.textSecondary,
        ),
      ),
    );
  }
}

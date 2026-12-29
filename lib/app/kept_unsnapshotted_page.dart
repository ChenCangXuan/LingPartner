/// 可疑版本页（契约 `09` §9.4.4 第 2 档的出口，D90）。
///
/// 这一页只服务一件事：把「崩在 journal 记账与对象落盘之间」的那些对象摆到用户
/// 面前，让他决定去留。三档处置里的第 2 档**保留盘上内容不动**、只记一条
/// `kept_unsnapshotted`，剩下的「去留」原本是悬空的——本页就是那个出口。
///
/// 两条纪律：
///
/// 1. **不做第四条写通道**：「确认保留」走既有的 `MemoryStore.write`（推进一次
///    revision），之后补一条 `recordInspectionAudit` 审计行。不删对象、不补
///    「追认快照」——旧内容由 `write` 自己留快照，日志行仍是提交标记。
/// 2. **不拼异常原文**：失败只按 `MemoryErrorCode` 映射固定人话（口径与
///    `mailProbeFailureWord` 一致）。路径与正文一律不进文案。
///
/// 「发现于」用文件 mtime：未决现场恰恰是「journal 行没落地」的崩溃窗口，账本里
/// 通常没有这一版的记录可作时间源；取不到就写「时间未知」，不编造。
library;

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show Clipboard, ClipboardData;
import 'package:path/path.dart' as p;

import '../core/extensions/context_extension.dart';
import '../core/logging/app_logger.dart';
import '../core/platform/permission_channel.dart';
import '../core/theme/app_spacing.dart';
import '../core/theme/partner_token_colors.dart';
import '../core/theme/partner_typography.dart';
import '../data/memory/memory_document.dart';
import '../data/memory/memory_errors.dart';
import '../data/memory/memory_store.dart';
import '../data/memory/memory_types.dart';
import '../devtest/automation_keys.dart';
import '../widgets/common/app_button.dart';
import '../widgets/common/app_card.dart';
import '../widgets/common/app_center_dialog.dart';
import '../widgets/common/app_confirm_dialog.dart';
import '../widgets/common/app_dialog_actions.dart';
import '../widgets/common/app_empty_state.dart';
import '../widgets/common/app_loading_state.dart';
import '../widgets/common/app_toast.dart';
import 'partner_page_scaffold.dart';

import 'package:dshpartner/core/theme/app_icons.dart';
/// 一行可疑版本在界面上的样子（判定来自 store，字节数与时间来自文件属性）。
class _Row {
  const _Row({required this.outcome, this.bytes, this.seenAt});

  final MemoryRepairOutcome outcome;

  /// 盘上字节数；读不到为 null（不编造）。
  final int? bytes;

  /// 盘上最后修改时间；读不到为 null（不编造）。
  final DateTime? seenAt;

  String get relativePath => outcome.relativePath;

  /// 副标题：「N 字节 · 发现于 <时间>」，时间取不到就写「时间未知」。
  String get subtitle {
    final String size = bytes == null ? '字节数读不到' : '$bytes 字节';
    if (seenAt == null) return '$size · 时间未知';
    return '$size · 发现于 ${_two(seenAt!.year, 4)}-${_two(seenAt!.month, 2)}-'
        '${_two(seenAt!.day, 2)} ${_two(seenAt!.hour, 2)}:'
        '${_two(seenAt!.minute, 2)}';
  }

  static String _two(int value, int width) =>
      value.toString().padLeft(width, '0');
}

class KeptUnsnapshottedPage extends StatefulWidget {
  const KeptUnsnapshottedPage({
    super.key,
    required this.store,
    required this.personaKey,
  });

  final MemoryStore store;
  final String personaKey;

  @override
  State<KeptUnsnapshottedPage> createState() => _KeptUnsnapshottedPageState();
}

class _KeptUnsnapshottedPageState extends State<KeptUnsnapshottedPage> {
  bool _loading = true;
  bool _readFailed = false;
  List<_Row> _rows = const <_Row>[];
  String? _word;
  String? _busyPath;

  /// 最近一次失败是不是「设备没空间了」。
  ///
  /// 只在 [MemoryErrorCode.storageFull] 时为真：这个失败**改内容解决不了**，
  /// 必须由人去清空间，所以除了文案之外还要给一个「去清理」的入口
  /// （契约 `04` §4.3.2 对 `memory-storage-full` 的硬要求）。
  ///
  /// 不用 `_word` 是否等于某句文案来反推：文案会改，判据不能跟着文案走。
  bool _storageFull = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    List<MemoryRepairOutcome> outcomes = const <MemoryRepairOutcome>[];
    bool failed = false;
    try {
      outcomes = await widget.store.pendingKeptUnsnapshotted(widget.personaKey);
    } on Object {
      // 方法自身承诺不抛；这里是第二道保险：读不到就当没读出来，不冒充「没有」。
      failed = true;
    }
    final List<_Row> rows = <_Row>[];
    for (final MemoryRepairOutcome outcome in outcomes) {
      rows.add(await _describe(outcome));
    }
    if (!mounted) return;
    setState(() {
      _loading = false;
      _readFailed = failed;
      _rows = rows;
    });
  }

  Future<_Row> _describe(MemoryRepairOutcome outcome) async {
    final File file = File(
      p.join(widget.store.personasRoot, widget.personaKey, outcome.relativePath),
    );
    int? bytes;
    DateTime? seenAt;
    try {
      bytes = await file.length();
      seenAt = await file.lastModified();
    } on Object {
      // 列目录与取属性之间被别处改掉：按「读不到」处理，不猜。
      bytes = null;
      seenAt = null;
    }
    return _Row(outcome: outcome, bytes: bytes, seenAt: seenAt);
  }

  Future<void> _confirm(_Row row) async {
    if (_busyPath != null) return;
    final bool? sure = await AppConfirmDialog.show(
      context,
      title: '确认保留这一版',
      content: '这一版没有提交记录，保留后它会成为正式内容，之前那一版会留在回退点里',
      confirmLabel: '确认保留',
      destructive: false,
    );
    if (sure != true || !mounted) return;

    final String relativePath = row.relativePath;
    setState(() {
      _busyPath = relativePath;
      _word = null;
      _storageFull = false;
    });

    String? raw;
    try {
      raw = await widget.store.readRaw(widget.personaKey, relativePath);
    } on Object {
      raw = null;
    }

    String word;
    bool storageFull = false;
    MemoryWriteResult? written;
    if (raw == null) {
      word = '这条待确认记录已经不在盘上了';
    } else {
      final MemoryDocument? doc = MemoryDocument.tryParse(raw);
      if (doc == null) {
        word = '这一版读不懂，不能确认保留';
      } else {
        final int current = doc.revision ?? 0;
        final Map<String, Object?> frontMatter = Map<String, Object?>.of(
          doc.frontMatter,
        );
        frontMatter['revision'] = current + 1;
        try {
          written = await widget.store.write(
            personaKey: widget.personaKey,
            relativePath: relativePath,
            frontMatter: frontMatter,
            body: doc.body,
            existingRevision: current,
            extra: _contextFor(doc),
            actorKind: 'system',
            note: 'inspector:confirm_kept',
          );
          word = '已确认保留，这一版现在是正式内容';
        } on MemoryWriteException catch (error) {
          storageFull = error.code == MemoryErrorCode.storageFull;
          word = _writeFailureWord(
            code: error.code,
            detail: error.detail,
            isPortrait: doc.type == MemoryType.portrait,
          );
        } on Object {
          word = '没改成';
        }
      }
    }

    final MemoryWriteResult? result = written;
    if (result != null) {
      // 审计行是「谁在什么时候把可疑版本追认了」的唯一凭据。它写不进去不反过来
      // 把已经成功的转正报成失败——只落日志。
      try {
        await widget.store.recordInspectionAudit(
          personaKey: widget.personaKey,
          objectId: result.objectId,
          relativePath: relativePath,
          revision: result.revision,
          contentHash: result.contentHash,
          note: 'inspector:confirm_kept path=$relativePath',
        );
      } on Object catch (_) {
        AppLogger.instance.w(
          '确认记录保存失败，请稍后重试',
          tag: LogTag.db,
        );
      }
    }

    if (!mounted) return;
    setState(() {
      _busyPath = null;
      _word = word;
      _storageFull = storageFull;
    });
    // 成功、对象消失、内容读不懂都要刷新：列表以盘上现状为准。
    await _load();
  }

  /// 失败分因的固定人话（不拼异常串、不拼路径）。
  ///
  /// ## 画像被校验器拒收时为什么单独给一句话（D98）
  ///
  /// 画像（L4 快照）不是一条事实，而是一张八格表：日期区间、状态、每行的证据
  /// 引用各自有形态要求，校验器逐项 fail-closed 拒收（`05` §5.3.1 / §5.4.3）。
  /// 用户在这一页点「确认保留」时，若盘上这一版画像本身写坏了，校验器返回
  /// `invalid` + 以 `portrait_` 开头的 `detail`；此前一律落到「没改成」三个字，
  /// 用户既不知道哪一类不合格，也不知道下一步做什么——这是 D98 要补的那一段。
  ///
  /// 三条纪律：
  ///
  /// 1. **不把 `detail` 原文给用户**：它是给开发者看的稳定串（带字段值、行内容），
  ///    可能含路径与正文片段，直接显示既看不懂也漏内容（本页 §「不拼异常原文」）。
  /// 2. **不放宽校验器**：拒收是正确行为；这里只换一句人能照着做的话。
  /// 3. **只在画像 + `invalid` + `portrait_` 前缀时换**：其它码（冲突、写不进去、
  ///    未知提交）的处置各不相同，不能被这句话盖掉。
  String _writeFailureWord({
    required MemoryErrorCode code,
    required String detail,
    bool isPortrait = false,
  }) {
    if (code == MemoryErrorCode.invalid &&
        isPortrait &&
        detail.startsWith('portrait_')) {
      return '没改成：这一版画像的写法不合格——日期区间、状态、每行的证据引用三处里'
          '有一处不对。打开这个文件按画像格式改好，再回来点确认保留。';
    }
    return switch (code) {
      MemoryErrorCode.conflict => '没改成：盘上和刚才读到的不一样，刷新后再试',
      MemoryErrorCode.unavailable => '没改成：写不进去',
      MemoryErrorCode.storageFull => '没存下：这台设备的空间不够了，清理一些文件后再试',
      MemoryErrorCode.invalid || MemoryErrorCode.unknownCommit => '没改成',
    };
  }

  /// 校验上下文：**只从对象自己的 front-matter 取证**。
  ///
  /// `MemoryStore.write` 的校验器（§4.2.3 第 5 项）要求每个 `sources` 元素能解析到
  /// 已知对象、会话、任务、记录、事件或文件。这些真源分布在三个库里，而本页按
  /// 约定只收 `MemoryStore` 与 personaKey，拿不到库。
  ///
  /// 这里登记的是**已在盘上、马上就要被写成正式版的那一份 front-matter 自己的
  /// 引用**：本页不新增引用、不改引用，只是把同一份内容重新提交一次。引用是否
  /// 真的还在，由巡检第 1 项按三张库的真源判定（§9.8.2），不靠这条路径兜底。
  /// 未知前缀**不登记**，让校验器照旧 fail-closed 拒掉。
  MemoryValidationContextExtra _contextFor(MemoryDocument doc) {
    final Set<String> objectIds = <String>{};
    final Set<String> sessionIds = <String>{};
    final Set<String> causeIds = <String>{};
    final Set<String> taskIds = <String>{};
    final Set<String> recordIds = <String>{};
    final Set<String> filePaths = <String>{};
    final String? id = doc.id;
    if (id != null && id.isNotEmpty) objectIds.add(id);
    final Object? sources = doc.frontMatter['sources'];
    if (sources is List) {
      for (final Object? entry in sources) {
        final String source = entry?.toString() ?? '';
        if (source.isEmpty) continue;
        final int colon = source.indexOf(':');
        if (colon <= 0) {
          // 无冒号即心智对象 ID（校验器同款口径）。
          objectIds.add(source);
          continue;
        }
        final String kind = source.substring(0, colon);
        final String rest = source.substring(colon + 1);
        if (rest.isEmpty) continue;
        switch (kind) {
          case 'session':
            sessionIds.add(rest);
          case 'event':
            causeIds.add(rest);
          case 'task':
            taskIds.add(rest);
          case 'record':
            recordIds.add(rest);
          case 'file':
            filePaths.add(rest);
          // `day:` 由校验器按日历日形态判定，不需要登记。
        }
      }
    }
    return MemoryValidationContextExtra(
      knownObjectIds: objectIds,
      knownSessionIds: sessionIds,
      knownCauseIds: causeIds,
      knownTaskIds: taskIds,
      knownRecordIds: recordIds,
      knownFilePaths: filePaths,
    );
  }

  void _observe() {
    // 「继续观察」不写盘、不写 journal：对象保持未决，巡检第 6 项如实继续报。
    setState(() => _word = '先放着，什么都没改');
  }

  @override
  Widget build(BuildContext context) {
    return PartnerPageScaffold(
      pageKey: AutomationKeys.partnerKeptUnsnapshottedPage,
      title: '待确认记忆',
      body: _loading
          ? const Center(child: AppLoadingState(message: '正在读记忆'))
          : ListView(
              children: <Widget>[
                _intro(context),
                if (_readFailed) ...<Widget>[
                  AppEmptyState(
                    icon: AppIcons.error,
                    title: '读不到',
                    description: '这次没读出来，过一会儿再进来看看',
                  ),
                ] else if (_rows.isEmpty) ...<Widget>[
                  AppEmptyState(
                    icon: AppIcons.checkCircle,
                    title: '没有等你决定的记录',
                    description: '记忆和日志对得上，没有需要你拍板的版本',
                  ),
                ] else ...<Widget>[
                  for (final _Row row in _rows)
                    Padding(
                      padding: const EdgeInsets.only(bottom: AppSpacing.md),
                      child: _buildRow(context, row),
                    ),
                ],
                if (_word != null) _wordText(context, _word!),
                if (_storageFull) _cleanupEntry(context),
              ],
            ),
    );
  }

  Widget _intro(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    return Padding(
      padding: const EdgeInsets.only(bottom: AppSpacing.lg),
      child: Text(
        '这些待确认记录的磁盘内容和日志最后一次记账对不上：可能是写着写着断电了。'
        '留着，它就是正式内容；你也可以先放着不管。',
        style: TextStyle(
          fontSize: PartnerTypography.bodySmall,
          height: AppSpacing.textLineHeightRelaxed,
          color: tokens.textSecondary,
        ),
      ),
    );
  }

  Widget _buildRow(BuildContext context, _Row row) {
    final PartnerTokenColors tokens = context.tokenColors;
    final bool busy = _busyPath != null;
    return AppCard(
      nesting: AppCardNesting.leaf,
      inset: AppCardInset.standard,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(
            _middleEllipsis(row.relativePath),
            style: TextStyle(
              fontSize: PartnerTypography.bodyMedium,
              color: tokens.textPrimary,
            ),
          ),
          const SizedBox(height: AppSpacing.xs),
          Text(
            row.subtitle,
            style: TextStyle(
              fontSize: PartnerTypography.bodySmall,
              color: tokens.textSecondary,
            ),
          ),
          const SizedBox(height: AppSpacing.md),
          Row(
            children: <Widget>[
              AppButton(
                key: ValueKey<String>(
                  '${AutomationKeys.partnerKeptUnsnapshottedConfirmPrefix}'
                  '${row.relativePath}',
                ),
                label: _busyPath == row.relativePath ? '正在保留' : '确认保留',
                size: AppButtonSize.small,
                onPressed: busy ? null : () => _confirm(row),
              ),
              const SizedBox(width: AppSpacing.md),
              AppButton(
                label: '继续观察',
                variant: AppButtonVariant.secondary,
                size: AppButtonSize.small,
                onPressed: busy ? null : _observe,
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _wordText(BuildContext context, String word) {
    final PartnerTokenColors tokens = context.tokenColors;
    return Padding(
      padding: const EdgeInsets.only(top: AppSpacing.md),
      child: Text(
        word,
        style: TextStyle(
          fontSize: PartnerTypography.bodySmall,
          color: tokens.textSecondary,
        ),
      ),
    );
  }

  /// 空间不足时的清理入口。
  ///
  /// 契约 `04` §4.3.2 对这一码的要求是「界面给清理入口」，`09` §9.3.3 再补一句
  /// 「不许静默丢弃本次巩固结果当作成功」——所以这里不是一句提示就完，要点开
  /// 一个能真动手的面板，且关掉之后仍回到本页、那一行还在。
  ///
  /// 为什么是中央弹窗而不是跳到设置里的「存储空间」卡：本页是伙伴指纹页 push
  /// 出来的独立路由，底栏那套 `shellNavigate('settings')` 会先 `_popInnerToRoot()`
  /// 把本页一起退掉（`lib/app/app_shell.dart::_onSelectWire`），用户就丢了正在
  /// 处理的这一行；设置二级页又是 `SettingsHost` 的页内状态，没有跨路由深链。
  /// `AppCenterDialog` 用 `useRootNavigator: false`，遮罩不盖底栏（`07` §7.17
  /// 第 3 条），关掉即回本页。
  Widget _cleanupEntry(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(top: AppSpacing.md),
      child: Align(
        alignment: Alignment.centerLeft,
        child: AppButton(
          key: AutomationKeys.partnerKeptUnsnapshottedCleanup,
          label: '去清理',
          variant: AppButtonVariant.secondary,
          size: AppButtonSize.small,
          onPressed: _openCleanup,
        ),
      ),
    );
  }

  Future<void> _openCleanup() async {
    final String storagePath = p.dirname(widget.store.personasRoot);
    await AppCenterDialog.showWithTitle<void>(
      context,
      title: '清理存储空间',
      subtitle: '记忆写不进去，通常是这台设备的存储满了',
      child: Builder(
        builder: (BuildContext dialogContext) {
          final PartnerTokenColors tokens = dialogContext.tokenColors;
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Text(
                '删掉一些不用的照片、视频或其它应用的数据，再回来点「确认保留」。'
                '这次没写进去的这一版还在盘上，不会丢。',
                style: TextStyle(
                  fontSize: PartnerTypography.bodySmall,
                  height: AppSpacing.textLineHeightRelaxed,
                  color: tokens.textSecondary,
                ),
              ),
              const SizedBox(height: AppSpacing.md),
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Expanded(
                    child: Text(
                      '应用的存储位置：$storagePath',
                      style: TextStyle(
                        fontSize: PartnerTypography.bodySmall,
                        color: tokens.textTertiary,
                      ),
                    ),
                  ),
                  const SizedBox(width: AppSpacing.sm),
                  AppButton(
                    label: '复制位置',
                    variant: AppButtonVariant.secondary,
                    size: AppButtonSize.small,
                    corner: AppButtonCorner.dialog,
                    onPressed: () => _copyStoragePath(storagePath),
                  ),
                ],
              ),
              const SizedBox(height: AppSpacing.lg),
              AppDialogActions(
                confirmLabel: '打开应用信息',
                onConfirm: _openAppInfo,
                cancelLabel: '关掉',
                onCancel: () => Navigator.of(dialogContext).pop(),
              ),
            ],
          );
        },
      ),
    );
  }

  /// 跳本应用在系统设置里的信息页（那里能清缓存、能看占用）。
  ///
  /// 复用 `PermissionChannel.openAppDetails`：原生侧走
  /// `Settings.ACTION_APPLICATION_DETAILS_SETTINGS`，是本工程已有的唯一
  /// 「跳系统设置」通道（本批禁改 `android/`，不为这个按钮新增依赖）。
  Future<void> _openAppInfo() async {
    final bool opened = await const PermissionChannel().openAppDetails();
    if (opened || !mounted) return;
    AppToast.show(
      context,
      message: '没能打开系统设置，你可以从桌面进设置里清理',
      type: ToastType.warning,
    );
  }

  Future<void> _copyStoragePath(String storagePath) async {
    await Clipboard.setData(ClipboardData(text: storagePath));
    if (!mounted) return;
    AppToast.show(context, message: '存储位置已复制');
  }

  /// 过长路径省略中段：留头留尾，中间一个省略号（路径两端信息量最大）。
  String _middleEllipsis(String path) {
    const int limit = 56;
    if (path.length <= limit) return path;
    const int keep = 26;
    return '${path.substring(0, keep)}…'
        '${path.substring(path.length - keep)}';
  }
}

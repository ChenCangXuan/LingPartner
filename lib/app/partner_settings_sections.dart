/// 记忆档案页下半的三块（W4 收轻）。
///
/// 收轻后只渲染三块：人格只读概览 → 记忆条目概览 → 清空入口。
/// 原来的六组（人格 / 记忆 / 巩固 / 模型 / 邮箱账号 / 可热改配置项）已拆走：
/// 巩固、模型、邮箱、热改分别迁到「我的伙伴设置」的对应页，本文件不再承载。
///
/// 动作结果一律**就地一行结果词**（不弹 Toast、不拼异常原文）；
/// 清空执行体在 `lib/app/settings/pages/memory_clear_runner.dart`。
library;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show rootBundle;

import '../../core/extensions/context_extension.dart';
import '../../core/partner/partner_copy.dart';
import '../../core/partner/persona_keys.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/partner_token_colors.dart';
import '../../core/theme/partner_typography.dart';
import '../../data/memory/memory_store.dart';
import '../../data/partner_data_layer.dart';
import '../../devtest/automation_keys.dart';
import '../../partner/persona_prompt.dart';
import '../../router/consolidation.dart';
import 'settings/settings_rows.dart';

import 'package:dshpartner/core/theme/app_icons.dart';

/// 手动跑一次巩固之后的结果词（裁定四/十二）。
///
/// 按钮按下**必有**结果词：被抑制时段拦住与运行完一轮是两件事，不能都
/// 写成「没跑」；证据源缺席或抛异常统一归到「这一轮没跑成」。
///
/// [portraitFailure] 是画像阶段的失败码（G6-2）。L1/L2 跑完了、画像没写成，
/// 说成「跑完一轮」是把用户当外人：他会以为画像更新了，之后发现画像停在
/// 上周也找不到原因。这一句只加在最强的那个分支上，其余分支一字不动——
/// 多一种结果词就少一处「点下去看不出区别」。
///
/// 本页不再自己跑巩固（已迁到「我的伙伴设置」的巩固页），这个函数留在这里
/// 是因为它按契约与画像失败词成对出现，调用点在巩固页。
String consolidateOutcomeWord({
  required ConsolidationRunResult? result,
  String? skippedCode,
  String? portraitFailure,
}) {
  if (result != null) {
    return portraitFailure == null
        ? '跑完一轮'
        : portraitFailureWord(portraitFailure);
  }
  if (skippedCode == 'suppressed_window') return '现在在免打扰时段，没跑';
  return '这一轮没跑成';
}

/// 画像失败码 → 一句人话（D116）。
///
/// 以前所有画像失败都说同一句「今天的画像没写成」，用户看不出到底是模型没接上、
/// 模型出错、还是存不进去——而这几件事要修的地方完全不同。这里按码分七档，
/// 只改说法，不改判定：凡是画像没写成，句子都从「跑完一轮，但」起头。
///
/// 最后一档是保底句，逐字等于 G6-2 那句：未知码、`portrait_format:` 与
/// `portrait_error:` 都落在这里，老断言继续通过。
String portraitFailureWord(String code) {
  if (code.startsWith('no-model-channel')) {
    return '跑完一轮，但没接上模型，今天的画像没写成';
  }
  if (code.startsWith('model-error:') || code.startsWith('model-unexpected:')) {
    return '跑完一轮，但模型那边出错，今天的画像没写成';
  }
  if (code.startsWith('write-rejected:')) {
    return '跑完一轮，但今天的画像没存下来';
  }
  if (code.startsWith('evidence_ref_missing')) {
    return '跑完一轮，但画像里的证据对不上，没写成';
  }
  if (code.startsWith('readback-missing')) {
    return '跑完一轮，但画像存了又读不回来';
  }
  const List<String> modelSideEmpty = <String>[
    'no-evidence',
    'bad-json',
    'not-an-object',
    'no-cells',
    'empty-grid',
  ];
  for (final String prefix in modelSideEmpty) {
    if (code.startsWith(prefix)) return '跑完一轮，但模型没给出能用的画像';
  }
  return '跑完一轮，但今天的画像没写成';
}

/// 无法确定当前人格时，档案首段统一说明影响范围。
const String kSettingsNotReadyNote = '关系与基调、人格设定和记忆暂不可用。';

/// 记忆条目读不到时的统一措辞（两块只读概览用）。
const String kMemoryToolsNotReadyNote = '数据层没就绪，这三项暂时打不开';

class PartnerSettingsSections extends StatefulWidget {
  const PartnerSettingsSections({
    super.key,
    required this.dataReady,
    this.personaKey,
    this.layer,
    this.readAsset,
    this.clearNote,
    this.onClearMemory,
    this.keptUnsnapshottedLoader,
    this.onOpenKeptUnsnapshotted,
    this.onOpenPersonaPanel,
  });

  /// 档案未就绪时禁用依赖数据的动作。
  final bool dataReady;

  final String? personaKey;
  final PartnerDataLayer? layer;

  /// 人格资产读取缝（测试注入）；缺省走 `rootBundle.loadString`。
  final Future<String?> Function(String path)? readAsset;

  /// 非空即「本期不可用」：清空入口置灰，副标题换成这句。
  final String? clearNote;

  /// 清空执行体（在页面层）；返回就地显示的结果词。
  final Future<String?> Function()? onClearMemory;

  /// 「可疑版本」行的计数 loader（契约 `09` §9.4.4 第 2 档，D90）。
  ///
  /// **只读**：由页面层注入 `MemoryStore.pendingKeptUnsnapshotted`，本块只拿它的
  /// 长度决定副标题，不碰别的 store 方法。null 即「读不到」，行同时置灰。
  final Future<List<MemoryRepairOutcome>> Function()? keptUnsnapshottedLoader;

  /// 「可疑版本」页的跳转（在页面层建路由，本块不 import 具体页）。
  final Future<void> Function()? onOpenKeptUnsnapshotted;

  /// 直达伙伴自我认知面板的快捷入口（切断设置回环）。
  final VoidCallback? onOpenPersonaPanel;

  @override
  State<PartnerSettingsSections> createState() =>
      _PartnerSettingsSectionsState();
}

class _PartnerSettingsSectionsState extends State<PartnerSettingsSections> {
  /// 「重载人格」的结果词。
  String? _personaWord;
  bool _busy = false;

  /// 记忆对象个数；null = 还没读出来。
  String? _objectWord;

  /// 「可疑版本」计数；null = 还没读出来。
  String? _keptWord;

  @override
  void initState() {
    super.initState();
    _loadCounts();
  }

  @override
  void didUpdateWidget(PartnerSettingsSections oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.personaKey != widget.personaKey ||
        oldWidget.layer != widget.layer) {
      _loadCounts();
    }
  }

  /// 两块只读概览的计数：记忆对象数 + 可疑版本数。读不到一律写「读不到」。
  Future<void> _loadCounts() async {
    final PartnerDataLayer? layer = widget.layer;
    final String? key = widget.personaKey;

    String objectWord;
    if (layer == null || key == null) {
      objectWord = '读不到';
    } else {
      try {
        objectWord = '${(await layer.memoryStore.listObjects(key)).length} 个';
      } on Object {
        objectWord = '读不到';
      }
    }

    final Future<List<MemoryRepairOutcome>> Function()? loader =
        widget.keptUnsnapshottedLoader;
    String keptWord;
    if (loader == null) {
      keptWord = '读不到';
    } else {
      try {
        final List<MemoryRepairOutcome> pending = await loader();
        keptWord = pending.isEmpty
            ? '没有等你决定的记录'
            : '${pending.length} 条记录等你决定去留';
      } on Object {
        keptWord = '读不到';
      }
    }

    if (!mounted) return;
    setState(() {
      _objectWord = objectWord;
      _keptWord = keptWord;
    });
  }

  Future<void> _reloadPersona() async {
    final String? key = widget.personaKey;
    if (key == null) return;
    setState(() {
      _busy = true;
      _personaWord = null;
    });
    String word;
    try {
      final PersonaParseResult result = await PersonaPromptParser.parse(
        personaKey: key,
        readAsset:
            widget.readAsset ?? (String path) => rootBundle.loadString(path),
      );
      word = result.ok ? '已重读人格资产' : '没读成：${result.code}';
    } catch (_) {
      word = '没读成';
    }
    if (!mounted) return;
    setState(() {
      _busy = false;
      _personaWord = word;
    });
  }

  Future<void> _clear() async {
    final Future<String?> Function()? run = widget.onClearMemory;
    if (run == null || _busy) return;
    setState(() => _busy = true);
    final String? word = await run();
    if (!mounted) return;
    setState(() {
      _busy = false;
      _personaWord = null;
      _clearWord = word;
    });
    await _loadCounts();
  }

  /// 清空的结果词（成功那句或失败词）。
  String? _clearWord;

  @override
  Widget build(BuildContext context) {
    final String? key = widget.personaKey;
    final bool personaEnabled = widget.dataReady && key != null;
    final bool clearReady = widget.dataReady && widget.layer != null;
    final bool keptReady =
        widget.dataReady &&
        widget.keptUnsnapshottedLoader != null &&
        widget.onOpenKeptUnsnapshotted != null &&
        _keptWord != null;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        SettingsCard(
          key: AutomationKeys.partnerSettingsPersona,
          title: '人格',
          rows: <Widget>[
            SettingsInfoRow(
              label: '当前人格',
              value: key == null
                  ? '—'
                  : PartnerPersonaKeys.displayNameOf(
                      PartnerPersonaKeys.resolve(key),
                    ),
            ),
            SettingsRow(
              icon: AppIcons.refresh,
              title: '重载人格',
              subtitle: '重新读取人格资产，不改写人格文件',
              onTap: personaEnabled && !_busy ? _reloadPersona : null,
            ),
            SettingsRow(
              icon: AppIcons.aiSpark,
              title: '${PartnerCopy.pronoun}眼中的自己',
              subtitle: '查看或修订${PartnerCopy.pronoun}的自我认知与过往记录',
              rowKey: AutomationKeys.partnerFingerprintToSettings,
              onTap: widget.onOpenPersonaPanel,
            ),
            if (_personaWord != null) _Outcome(_personaWord!),
          ],
        ),
        SettingsCard(
          key: AutomationKeys.partnerSettingsMemory,
          title: '记忆',
          rows: <Widget>[
            SettingsInfoRow(
              label: '记忆条目',
              value: key == null ? '—' : _objectWord ?? '正在读',
            ),
            SettingsRow(
              icon: AppIcons.history,
              title: '可疑版本',
              subtitle: key == null ? null : _keptWord ?? '正在读',
              rowKey: AutomationKeys.partnerMemoryKeptUnsnapshotted,
              onTap: keptReady ? _openKept : null,
            ),
            // 破坏性入口靠 1dp 分隔线与上一行分开（契约 08 §8.12b.1）：
            // 「清空」这一行只是入口，点下去先弹二次确认，红色留给确认弹窗的
            // 最终执行按钮（「我确认清空」），入口本身保持中性色。
            Divider(
              height: AppSpacing.none,
              thickness: AppSpacing.dividerWidth,
              color: context.tokenColors.dividerLine,
            ),
            SettingsRow(
              icon: AppIcons.delete,
              title: '清空',
              subtitle: widget.clearNote ?? '删掉${PartnerCopy.pronoun}的记忆、画像与日记',
              rowKey: AutomationKeys.partnerMemoryClear,
              onTap: clearReady && widget.clearNote == null && !_busy
                  ? _clear
                  : null,
            ),
            if (_clearWord != null) _Outcome(_clearWord!),
          ],
        ),
      ],
    );
  }

  Future<void> _openKept() async {
    final Future<void> Function()? open = widget.onOpenKeptUnsnapshotted;
    if (open == null) return;
    await open();
    // 回来即刷新：那一页可能刚把一个对象转正了。
    await _loadCounts();
  }
}

class _Outcome extends StatelessWidget {
  const _Outcome(this.text);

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
          color: tokens.textSecondary,
        ),
      ),
    );
  }
}

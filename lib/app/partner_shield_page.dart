import 'package:flutter/material.dart';

import '../core/extensions/context_extension.dart';
import '../core/partner/partner_copy.dart';
import '../core/platform/permission_channel.dart';
import '../core/theme/app_spacing.dart';
import '../core/theme/partner_token_colors.dart';
import '../core/theme/partner_typography.dart';
import '../core/theme/semantic_colors.dart';
import '../core/theme/folio_tokens.dart';
import 'partner_home_folio.dart';
import '../devtest/automation_keys.dart';
import '../devtest/debug_switch.dart';
import '../widgets/common/app_button.dart';
import '../widgets/common/app_card.dart';
import '../widgets/common/app_confirm_dialog.dart';
import '../widgets/common/app_empty_state.dart';
import '../widgets/common/app_error_state.dart';
import '../widgets/common/app_info_pill.dart';
import '../widgets/common/app_loading_state.dart';
import '../widgets/common/app_pill.dart';
import '../widgets/common/app_overflow_menu.dart';
import '../widgets/common/app_segmented_control.dart';
import '../widgets/common/app_toast.dart';
import '../widgets/common/app_toggle.dart';
import '../worker/phone/intercept_rules.dart';
import '../worker/phone/notification_hub.dart';
import '../worker/phone/phone_carrier.dart';
import '../worker/phone/phone_control_channel.dart';
import '../worker/phone/phone_worker_assembly.dart';
import 'partner_page_scaffold.dart';

import 'package:dshpartner/core/theme/app_icons.dart';

/// 盾牌页（权限与拦截）：权限五项 + 通知拦截三块（契约 `08` §8.6）。
///
/// ## 这一页要回答什么
///
/// 只有三件事：她**现在**能碰哪些东西（五项权限与状态）、她按什么规则拦通知、
/// 拦下来的有没有冤案。从伙伴主页进入先看权限，从通知拦截设置进入先看规则。
///
/// ## 只呈现，不代做决定
///
/// - 权限只有「一次授权一直默认」：本页只查看与撤销，不按次弹窗、不做降级替代路径。
///   授没授权以系统答案为准；发起授权回 true 只表示**已发起**，从系统设置回来一律
///   重读，不假设已经开了。
/// - 规则与统计只读：不新建、不删除、不编辑规则。误拦反馈只写一次
///   reportFalsePositive，**不改写 pattern / action / source / enabled**。
/// - 不画图表、不算比率、不把拦截结果送进主对话（§8.6.3 四条）。
///
/// ## 五项权限的闭集
///
/// 无障碍 / 通知监听 / 短信 / 相册 / 文件（授权过的文件夹）。不增第六项；
/// 邮箱、使用情况、精确闹钟、悬浮窗、电池优化都不属于这一页。
///
/// ## 「文件」行的撤销为什么多一颗按钮（D91）
///
/// 其它四项的撤销是「去设置」：系统里那个开关归用户，本机没有第二份记录可撤。
/// 目录树不一样——takePersistableUriPermission 的授权**和本机记账是两份**，
/// 只跳系统设置会留下「本本说选过、系统说撤了」的错位；只在本地忘掉又等于
/// 系统里还亮着。所以这一行撤销时两边一起撤（PhoneCarrier.forgetSafTree），
/// 且撤销前二次确认：撤销后她就真读不到了。撤销完状态一律重读，不本地先翻。
///
/// ## 「读不到」为什么不折成「未开启」
///
/// 通道层的 PermissionGrant.unknown 是「我没问出答案」（非 Android、通道未注册、
/// 载体缺席、回包类型不符），它与「答案是没开」是两件事。本页如实写「读不到」，
/// 并且**照常给撤销入口**——系统设置页总是跳得到的，用户在那里能看到真实开关。
///
/// ## 「文件」为什么不走存储权限
///
/// 这一行的状态读的是 SAF 目录树（有没有持久化授权过的文件夹），而整机存储权限
/// 与目录树是两码事：给了存储权限也不会产生目录树，这一行永远点不亮。所以入口
/// 必须是「选目录」，不是「要存储权限」（裁定十）。
///
/// ## 原生侧改动必须整包重装
///
/// 前四项的撤销入口走 dshpartner/permissions 的 appDetails.open（Kotlin 侧
/// PermissionBridge）。原生侧新增方法不能靠热重载生效：视觉走查前必须重建宿主，
/// 只热重载会看到旧原生实现。
class PartnerShieldPage extends StatefulWidget {
  const PartnerShieldPage({
    super.key,
    this.permissions = const PermissionChannel(),
    this.carrier,
    this.rules,
    this.hub,
    this.controlChannel = const PhoneControlChannel(),
    this.embedded = false,
    this.rulesFirst = false,
  });

  /// 权限事实通道。可注入：单测用它固定各项读数。
  final PermissionChannel permissions;

  /// 载体。注入后 capability 不读 Platform.isAndroid、不碰 MethodChannel。
  final PhoneCarrier? carrier;

  /// 规则存储。缺省取当前 Worker 装配的那一份。
  final InterceptRuleStore? rules;

  /// 通知中转站。缺省取当前 Worker 装配的那一份。
  final PhoneNotificationHub? hub;

  /// 高级操控与安全护栏通道（V1.6-W6，支持单测注入假实现）。
  final PhoneControlChannel controlChannel;

  /// 是否内嵌于伙伴主页（内嵌时不渲染外层顶栏与骨架）。
  final bool embedded;

  /// 从设置里的「拦截规则」进入时，先展示规则与拦截记录。
  final bool rulesFirst;

  @override
  State<PartnerShieldPage> createState() => _PartnerShieldPageState();
}

/// 五项权限的闭集（顺序即页面顺序，不可重排）。
enum _ShieldPermission {
  accessibility('accessibility', '无障碍', PhoneCapabilities.accessibility),
  listener('listener', '通知监听', PhoneCapabilities.notificationAccess),
  sms('sms', '短信', PhoneCapabilities.sms),
  media('media', '相册', PhoneCapabilities.media),
  files('files', '文件（授权过的文件夹）', PhoneCapabilities.saf);

  const _ShieldPermission(this.suffix, this.title, this.capability);

  /// 行 key 的后缀（AutomationKeys.partnerShieldPermRowPrefix 加它）。
  final String suffix;

  /// 行标题（逐字照 §8.6.1 与 W2 细目）。
  final String title;

  /// 读数用的能力值（PhoneCapabilities 稳定串）。
  final String capability;
}

class _PartnerShieldPageState extends State<PartnerShieldPage>
    with WidgetsBindingObserver {
  /// 首帧为 true：读数回齐后整体替换，不做逐行闪入。
  bool _loading = true;

  /// 五项权限的事实读数（按能力值存）。
  Map<String, PermissionGrant> _grants = <String, PermissionGrant>{};

  /// 规则（含停用），按存储给的顺序。
  List<InterceptRule> _rules = const <InterceptRule>[];

  /// 命中统计。读不到时为 null——数值位留空串，不编造 0。
  InterceptStats? _stats;

  /// 被拦下的通知（只含 fold / drop）。
  List<PhoneNotificationRecord> _blocked = const <PhoneNotificationRecord>[];

  /// 已标记「这条拦错了」的记录键（按 PhoneNotificationRecord.key）。
  Set<String> _reported = <String>{};

  /// 高级操控与安全护栏状态快照（V1.6-W6）。
  PhoneControlStatus _controlStatus = PhoneControlStatus.unavailable();

  /// 每次刷新自增：连点两次时丢弃过期的回包。
  int _round = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    // 首帧后再读：initState 里 setState 会撞 build。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _refresh();
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  /// 从系统设置回来（resumed）重读。这是刷新，不是新增状态。
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _refresh();
  }

  /// 手机 Worker 未装配：规则与误拦读不到。
  bool get _runtimeMissing => PhoneWorkerRuntime.current == null;

  /// 真正可用的载体：注入的优先，否则取当前 Worker 装配的那一个。
  ///
  /// 「文件」行的入口要靠它弹目录选择器；页面本身不注入载体（首页直接
  /// const 构造），只认注入值的话真机上永远走不到选目录。
  PhoneCarrier? get _carrier =>
      widget.carrier ?? PhoneWorkerRuntime.current?.carrier;

  /// 权限块整段读不到：**载体缺席且 Worker 未装配**。单行失败不算整段。
  bool get _permissionUnavailable => widget.carrier == null && _runtimeMissing;

  InterceptRuleStore? _rulesStore() =>
      widget.rules ?? PhoneWorkerRuntime.current?.rules;

  PhoneNotificationHub? _hub() => widget.hub ?? PhoneWorkerRuntime.current?.hub;

  /// 读齐四块。逐项独立：一项失败不影响其它项。
  Future<void> _refresh() async {
    final int round = ++_round;
    final Map<String, PermissionGrant> grants = <String, PermissionGrant>{};
    for (final _ShieldPermission item in _ShieldPermission.values) {
      grants[item.capability] = await _readCapability(item.capability);
    }

    final InterceptRuleStore? store = _rulesStore();
    final PhoneNotificationHub? hub = _hub();
    final List<InterceptRule> rules = store?.list() ?? const <InterceptRule>[];
    final InterceptStats? stats = store?.stats();
    final List<PhoneNotificationRecord> blocked =
        hub?.blockedRecords() ?? const <PhoneNotificationRecord>[];
    final PhoneControlStatus controlStatus = await widget.controlChannel
        .readStatus();

    if (!mounted || round != _round) return;
    setState(() {
      _loading = false;
      _grants = grants;
      _rules = rules;
      _stats = stats;
      _blocked = blocked;
      _controlStatus = controlStatus;
    });
  }

  /// 读一项能力。永不抛：通道层已把异常折成 unknown。
  Future<PermissionGrant> _readCapability(String capability) =>
      widget.permissions.capability(capability, carrier: widget.carrier);

  /// 点一行（或行内「去设置」）：到系统里那一项去。返回后重读，不假设已经改了。
  ///
  /// - 无障碍 / 通知监听：直达对应系统设置页（支持高亮本应用）；
  /// - 短信 / 相册：未开启时先弹系统授权窗，已开启或永久拒绝时直达厂商权限配置页；
  /// - 文件：走 `PhoneCarrier.pickSafTree()`，载体缺席回落 `openAppDetails()`。
  Future<void> _open(_ShieldPermission item) async {
    if (item == _ShieldPermission.files) {
      final PhoneCarrier? carrier = _carrier;
      if (carrier == null) {
        await widget.permissions.openAppDetails();
      } else {
        await carrier.pickSafTree();
      }
    } else {
      await widget.permissions.openCapabilityPermission(
        item.capability,
        currentGrant: _grants[item.capability],
      );
    }
    if (mounted) await _refresh();
  }

  /// 撤销「文件」行：系统里的持久授权与本机记账两份，一起撤。
  ///
  /// 页面不带 treeId，先读当前授权的树再逐个撤。撤完一律重读，**不本地先把状态
  /// 翻成「未开启」**：伪造已撤销比没撤更糟——用户以为撤了，实际她还能读。
  /// 失败只给固定人话，不把异常类名或原文抛给用户。
  Future<void> _revokeSafTree() async {
    final PhoneCarrier? carrier = _carrier;
    if (carrier == null) return;
    final bool? confirmed = await AppConfirmDialog.show(
      context,
      title: '撤销文件夹授权？',
      content: '撤销后${PartnerCopy.pronoun}就读不到这个文件夹了。要重新授权，得再选一次目录。',
      confirmLabel: '撤销',
    );
    if (confirmed != true || !mounted) return;

    const String failureText =
        '没能撤销：这个文件夹的授权还留着。可以到系统设置里撤销它的访问权限，'
        '再回来重读。';
    final CarrierResult listed = await carrier.safTrees();
    final Object? rawTrees = listed is CarrierOk
        ? listed.payload['trees']
        : null;
    // 复制一份再遍历：载体在撤销后可能就地改自己的树列表，边遍历边改会炸。
    final List<Object?> trees = rawTrees is List
        ? rawTrees.cast<Object?>().toList(growable: false)
        : const <Object?>[];
    bool failed = listed is! CarrierOk;
    int revoked = 0;
    for (final Object? tree in trees) {
      final Object? treeId = tree is Map ? tree['treeId'] : null;
      if (treeId is! String || treeId.isEmpty) {
        failed = true;
        continue;
      }
      // 调试构建的造数开关（批 F / D103）：原生侧 `SafStore.forgetTree` 把
      // `SecurityException` 吞成成功，设备上造不出失败现场，失败文案只剩代码级
      // 读数。开关打开时**不发载体调用**、直接回失败回执——它是造数，不是伪造
      // 原生行为；不真撤也就不会把设备上已有的授权真撤掉，同一现场可以重拍。
      // release 里该 getter 恒假（`assert` 门），走的仍是真实载体。
      final CarrierResult result = debugSafRevokeFailure
          ? const CarrierFailure(
              'debug_saf_revoke_failure',
              hint: '批 F 造数开关：撤销一律回失败，好让模拟器拍到失败文案',
            )
          : await carrier.forgetSafTree(treeId: treeId);
      if (result is CarrierOk) {
        revoked += 1;
      } else {
        failed = true;
      }
    }
    if (!mounted) return;
    await _refresh();
    if (!mounted) return;
    if (failed || _grants[PhoneCapabilities.saf] == PermissionGrant.granted) {
      // 重读后还亮着也算没撤成：不报「已撤销」。
      _toast(failureText, isError: true);
    } else if (revoked > 0) {
      _toast('已撤销，${PartnerCopy.pronoun}读不到这个文件夹了。');
    }
  }

  /// 轻提示：本页是压在主对话之上的独立页，没有自己的 ScaffoldMessenger。
  void _toast(String message, {bool isError = false}) {
    AppToast.show(
      context,
      message: message,
      type: isError ? ToastType.error : ToastType.success,
    );
  }

  /// 标记一条误拦。**只写 falsePositives**：不改写正则、不改动作、不删规则。
  Future<void> _report(PhoneNotificationRecord record) async {
    final String? ruleId = record.ruleId;
    if (ruleId == null || ruleId.isEmpty) return;
    final InterceptRuleStore? store = _rulesStore();
    if (store == null) return;
    await store.reportFalsePositive(ruleId, record.key);
    if (!mounted) return;
    setState(() {
      _reported = <String>{..._reported, record.key};
      _stats = store.stats();
    });
  }

  @override
  Widget build(BuildContext context) {
    final Widget body = _buildBody();
    if (widget.embedded) {
      return KeyedSubtree(
        key: AutomationKeys.partnerShieldPage,
        child: Padding(
          padding: const EdgeInsets.symmetric(
            horizontal: AppSpacing.pageMargin,
          ),
          child: body,
        ),
      );
    }
    return PartnerPageScaffold(
      pageKey: AutomationKeys.partnerShieldPage,
      title: widget.rulesFirst ? '通知拦截' : '权限与拦截',
      body: body,
    );
  }

  Widget _buildBody() {
    if (_loading) {
      return const Center(child: AppLoadingState(message: '正在读权限与拦截规则'));
    }
    final PartnerTokenColors tokens = context.tokenColors;
    final int grantedCount = _ShieldPermission.values
        .where(
          (_ShieldPermission item) =>
              _grants[item.capability] == PermissionGrant.granted,
        )
        .length;
    final permissions = <Widget>[
      _buildSectionHeader(
        '权限',
        badge: _permissionUnavailable
            ? null
            : '已开 $grantedCount/${_ShieldPermission.values.length}',
        badgeTone: grantedCount == _ShieldPermission.values.length
            ? AppInfoPillTone.success
            : AppInfoPillTone.secondary,
      ),
      const SizedBox(height: AppSpacing.sm),
      ..._buildPermissionBlock(tokens),
      const SizedBox(height: AppSpacing.xl),
    ];
    return ListView(
      key: PageStorageKey(
        widget.rulesFirst ? 'settings.shield.rules' : 'partner.home.shield',
      ),
      primary: false,
      padding: const EdgeInsets.only(top: AppSpacing.md, bottom: AppSpacing.xl),
      children: <Widget>[
        if (!widget.rulesFirst) ...permissions,
        _buildSectionHeader(
          widget.rulesFirst ? '拦截规则' : '规则',
          badge: _rules.isEmpty ? null : '${_rules.length} 条',
        ),
        const SizedBox(height: AppSpacing.sm),
        _buildRulesBlock(tokens),
        const SizedBox(height: AppSpacing.xl),
        const FolioHeading('命中统计'),
        const SizedBox(height: AppSpacing.sm),
        _buildHitsBlock(tokens),
        const SizedBox(height: AppSpacing.xl),
        _buildSectionHeader(
          '误拦反馈',
          badge: _blocked.isEmpty ? null : '${_blocked.length} 条',
        ),
        const SizedBox(height: AppSpacing.sm),
        _buildFalsePositiveBlock(tokens),
        const SizedBox(height: AppSpacing.xl),
        if (widget.rulesFirst) ...permissions,
        const FolioHeading('高级操控与安全护栏'),
        const SizedBox(height: AppSpacing.sm),
        _buildAdvancedControlBlock(tokens),
      ],
    );
  }

  Widget _buildSectionHeader(
    String title, {
    String? badge,
    AppInfoPillTone badgeTone = AppInfoPillTone.secondary,
  }) {
    return FolioHeading(
      title,
      action: badge == null
          ? null
          : AppInfoPill(label: badge, tone: badgeTone, compact: true),
    );
  }

  // ---------------------------------------------------------------------------
  // 权限
  // ---------------------------------------------------------------------------

  List<Widget> _buildPermissionBlock(PartnerTokenColors tokens) {
    if (_permissionUnavailable) {
      return <Widget>[
        AppErrorState(
          title: '读不到权限状态',
          description: '后台服务正在启动，请稍后重新进入本页。',
          onRetry: _refresh,
        ),
      ];
    }
    return [
      for (final item in _ShieldPermission.values) ...[
        if (item != _ShieldPermission.values.first) const FolioRule(),
        _buildPermissionRow(item, tokens),
      ],
    ];
  }

  Widget _buildPermissionRow(
    _ShieldPermission item,
    PartnerTokenColors tokens,
  ) {
    final PermissionGrant? grant = _grants[item.capability];
    final String stateLabel = switch (grant) {
      PermissionGrant.granted => '已开启',
      PermissionGrant.denied => '未开启',
      PermissionGrant.unknown => '读不到',
      null => '读不到',
    };
    final bool granted = grant == PermissionGrant.granted;
    return Semantics(
      label: '${item.title}，$stateLabel',
      button: true,
      child: InkWell(
        key: ValueKey<String>(
          '${AutomationKeys.partnerShieldPermRowPrefix}${item.suffix}',
        ),
        onTap: () => _open(item),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: FolioTokens.entrySpace),
          child: FolioLine(
            caption: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  item.title,
                  style: PartnerTypography.cardTitle(
                    tokens,
                    size: PartnerTypography.bodyMedium,
                  ),
                ),
                const SizedBox(height: AppSpacing.xs),
                Wrap(
                  spacing: AppSpacing.sm,
                  runSpacing: AppSpacing.xs,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    AppInfoPill(
                      label: stateLabel,
                      tone: granted
                          ? AppInfoPillTone.success
                          : AppInfoPillTone.warning,
                      compact: true,
                    ),
                    Text(
                      PhoneCapabilityLabel.of(item.capability),
                      style: FolioTokens.caption(tokens),
                    ),
                  ],
                ),
              ],
            ),
            actions: [
              if (item == _ShieldPermission.files &&
                  granted &&
                  _carrier != null)
                AppPill(
                  key: AutomationKeys.partnerShieldFilesRevoke,
                  label: '撤销',
                  tone: AppPillTone.filterIdle,
                  onTap: _revokeSafTree,
                ),
              AppPill(
                label: '去设置',
                tone: AppPillTone.filterIdle,
                onTap: () => _open(item),
              ),
            ],
          ),
        ),
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // 规则
  // ---------------------------------------------------------------------------

  Widget _buildRulesBlock(PartnerTokenColors tokens) {
    final List<InterceptRule> regex = _rules
        .where((InterceptRule r) => r.source == InterceptRule.sourceRegex)
        .toList(growable: false);
    final List<InterceptRule> manual = _rules
        .where((InterceptRule r) => r.source == InterceptRule.sourceManual)
        .toList(growable: false);
    // 两段都空时，空态只在第一段渲染一次：同一句「她会在观察到通知后自己判断
    // 要不要建规则」说的是自动正则那一侧，贴在「手动添加」下面既不准确又重复
    // （裁定十一）。只有一段为空时，那一段照旧渲染自己的空态。
    final bool bothEmpty = regex.isEmpty && manual.isEmpty;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        _buildRuleGroup(
          groupKey: AutomationKeys.partnerShieldRuleRegex,
          title: widget.rulesFirst ? '自动匹配' : '生效中正则',
          rules: regex,
          showEmpty: true,
          tokens: tokens,
        ),
        const SizedBox(height: AppSpacing.md),
        _buildRuleGroup(
          groupKey: AutomationKeys.partnerShieldRuleManual,
          title: '手动添加',
          rules: manual,
          showEmpty: !bothEmpty,
          tokens: tokens,
        ),
      ],
    );
  }

  Widget _buildRuleGroup({
    required Key groupKey,
    required String title,
    required List<InterceptRule> rules,
    required bool showEmpty,
    required PartnerTokenColors tokens,
  }) {
    final List<Widget> children = <Widget>[
      Wrap(
        crossAxisAlignment: WrapCrossAlignment.center,
        children: <Widget>[
          Text(
            title,
            style: TextStyle(
              fontSize: PartnerTypography.bodySmall,
              fontWeight: FontWeight.w600,
              color: tokens.textSecondary,
            ),
          ),
          if (rules.isNotEmpty) ...<Widget>[
            const SizedBox(width: AppSpacing.xs),
            AppInfoPill(
              label: '${rules.length}',
              tone: AppInfoPillTone.tertiary,
              compact: true,
            ),
          ],
        ],
      ),
      const SizedBox(height: AppSpacing.sm),
    ];
    if (rules.isEmpty) {
      if (showEmpty) {
        children.add(
          AppEmptyState(
            icon: AppIcons.securityOff,
            title: '还没有拦截规则',
            description:
                '${PartnerCopy.pronoun}会在观察到通知后自己判断要不要建规则；你也可以直接让${PartnerCopy.pronoun}加一条。',
          ),
        );
      }
    } else {
      for (int i = 0; i < rules.length; i++) {
        if (i != 0) children.add(const FolioRule());
        children.add(_buildRuleRow(rules[i], tokens));
      }
    }
    return Column(
      key: groupKey,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: children,
    );
  }

  Widget _buildRuleRow(InterceptRule rule, PartnerTokenColors tokens) {
    final String? disabledReason = rule.disabledReason;
    return AppCard(
      selection: AppCardSelection.paper,
      inset: AppCardInset.compact,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          SelectableText(
            rule.pattern,
            contextMenuBuilder: AppTextSelectionMenu.editable,
            style: PartnerTypography.monoNum(
              tokens.textPrimary,
              size: PartnerTypography.uiMono,
              weight: FontWeight.w500,
            ),
          ),
          const SizedBox(height: AppSpacing.sm),
          Wrap(
            spacing: AppSpacing.s1_5,
            runSpacing: AppSpacing.xs,
            children: <Widget>[
              AppInfoPill(
                label: _actionLabel(rule.action),
                tone: AppInfoPillTone.primary,
                compact: true,
              ),
              AppInfoPill(
                label: '命中 ${rule.hits} 次',
                tone: AppInfoPillTone.secondary,
                compact: true,
              ),
            ],
          ),
          if (disabledReason != null) ...<Widget>[
            const SizedBox(height: AppSpacing.xs),
            // 「已自动停用」单独成项，不混进上面那行生效口径。
            Text(
              '已自动停用：$disabledReason',
              style: TextStyle(
                fontSize: PartnerTypography.caption,
                color: SemanticColors.warningOf(context),
              ),
            ),
          ],
        ],
      ),
    );
  }

  /// 动作词闭集四项（§8.6.2）。
  String _actionLabel(RuleAction action) => switch (action) {
    RuleAction.fold => '折叠',
    RuleAction.highlight => '高亮',
    RuleAction.drop => '丢弃',
    RuleAction.allow => '放行',
  };

  // ---------------------------------------------------------------------------
  // 命中统计
  // ---------------------------------------------------------------------------

  Widget _buildHitsBlock(PartnerTokenColors tokens) {
    final InterceptStats? stats = _stats;
    return AppCard(
      selection: AppCardSelection.paper,
      inset: AppCardInset.none,
      child: Column(
        key: AutomationKeys.partnerShieldHits,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          _buildStatRow('拦下多少条', stats?.hits, tokens),
          const FolioRule(),
          _buildStatRow('误标多少条', stats?.falsePositives, tokens),
        ],
      ),
    );
  }

  Widget _buildStatRow(String label, int? value, PartnerTokenColors tokens) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: FolioTokens.entrySpace),
      child: Row(
        children: <Widget>[
          Expanded(
            child: Text(
              label,
              style: TextStyle(
                fontSize: PartnerTypography.bodySmall,
                color: tokens.textSecondary,
              ),
            ),
          ),
          Flexible(
            child: Text(
              value?.toString() ?? '',
              style: FolioTokens.number(tokens.primaryText),
            ),
          ),
        ],
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // 误拦反馈
  // ---------------------------------------------------------------------------

  Widget _buildFalsePositiveBlock(PartnerTokenColors tokens) {
    final List<Widget> children = <Widget>[];
    if (_blocked.isEmpty) {
      children.add(const AppEmptyState(compact: true, title: '还没有被拦下的通知'));
    } else {
      for (int i = 0; i < _blocked.length; i++) {
        if (i != 0) children.add(const SizedBox(height: AppSpacing.sm));
        children.add(_buildBlockedRow(_blocked[i], tokens));
      }
    }
    return Column(
      key: AutomationKeys.partnerShieldFalsePositive,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: children,
    );
  }

  Widget _buildBlockedRow(
    PhoneNotificationRecord record,
    PartnerTokenColors tokens,
  ) {
    final String? ruleId = record.ruleId;
    final bool hasRule = ruleId != null && ruleId.isNotEmpty;
    final bool reported = _reported.contains(record.key);
    return AppCard(
      selection: AppCardSelection.paper,
      inset: AppCardInset.none,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: FolioTokens.entrySpace),
        child: FolioLine(
          caption: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(record.app, style: FolioTokens.caption(tokens)),
              const SizedBox(height: AppSpacing.xs),
              Text(
                record.title,
                style: PartnerTypography.cardTitle(
                  tokens,
                  size: PartnerTypography.bodyMedium,
                ),
              ),
              if (!hasRule)
                Text('这条没有对应的规则，暂时无法标记', style: FolioTokens.caption(tokens)),
            ],
          ),
          actions: [
            if (hasRule) ...[
              if (reported)
                const AppInfoPill(
                  label: '已记录',
                  tone: AppInfoPillTone.secondary,
                  compact: true,
                )
              else
                AppButton(
                  label: '这条拦错了',
                  variant: AppButtonVariant.text,
                  size: AppButtonSize.small,
                  onPressed: () => _report(record),
                ),
            ],
          ],
        ),
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // 高级操控与安全护栏（V1.6-W6）
  // ---------------------------------------------------------------------------

  Future<void> _requestShizuku() async {
    final PhoneControlStatus next = await widget.controlChannel
        .requestShizukuPermission();
    if (!mounted) return;
    setState(() => _controlStatus = next);
    if (next.shizukuGranted) {
      _toast('Shizuku 通道已授权');
    } else if (!next.shizukuInstalled) {
      _toast('未检测到 Shizuku 或 Sui，请先在本机安装并启动后再授权。', isError: true);
    } else if (!next.shizukuAlive) {
      _toast('Shizuku 服务暂未运行，请先打开 Shizuku 应用启动服务。', isError: true);
    }
  }

  Future<void> _grantSecureSettings() async {
    final PhoneControlStatus next = await widget.controlChannel
        .grantSecureSettings();
    if (!mounted) return;
    setState(() => _controlStatus = next);
    if (next.writeSecureSettings) {
      _toast('无障碍自动保活已就绪');
    } else {
      _toast('需要先完成 Shizuku 授权后才能授予保活能力。', isError: true);
    }
  }

  Future<void> _updateConfirmPolicy(SafetyConfirmPolicy policy) async {
    final PhoneControlStatus next = await widget.controlChannel.updatePolicy(
      policy: policy,
    );
    if (!mounted) return;
    setState(() => _controlStatus = next);
  }

  Future<void> _toggleFinanceGuard(bool locked) async {
    if (!locked) {
      final bool? confirmed = await AppConfirmDialog.show(
        context,
        title: '解除金融与支付硬拦截？',
        content: '解除后银行与支付类应用将不再被默认拦截，但每次操作仍会弹窗向你逐次确认。建议保持开启，你随时可以重新打开。',
        confirmLabel: '确认解除',
        destructive: false,
      );
      if (confirmed != true || !mounted) return;
    }
    final PhoneControlStatus next = await widget.controlChannel.updatePolicy(
      financeGuardLocked: locked,
    );
    if (!mounted) return;
    setState(() => _controlStatus = next);
  }

  Future<void> _toggleSocialConfirm(bool enabled) async {
    final PhoneControlStatus next = await widget.controlChannel.updatePolicy(
      socialPerActionConfirm: enabled,
    );
    if (!mounted) return;
    setState(() => _controlStatus = next);
  }

  Future<void> _toggleAndroidShell(bool enabled) async {
    if (enabled) {
      final bool? confirmed = await AppConfirmDialog.show(
        context,
        title: '开启本机命令执行？',
        content: '开启后允许通过 Shizuku 执行本机命令；每次执行前都会弹出原生确认框完整展示命令原文、运行身份与超时时间，需你亲手点击确认才会执行，你随时可以关闭此开关。',
        confirmLabel: '确认开启',
        destructive: false,
      );
      if (confirmed != true || !mounted) return;
    }
    final PhoneControlStatus next = await widget.controlChannel.updatePolicy(
      androidShellEnabled: enabled,
    );
    if (!mounted) return;
    setState(() => _controlStatus = next);
  }

  Widget _buildAdvancedControlBlock(PartnerTokenColors tokens) {
    final PhoneControlStatus status = _controlStatus;
    final String shizukuSummary = status.shizukuGranted
        ? (status.isSui ? 'Sui 通道已授权' : 'Shizuku 通道已授权')
        : status.shizukuAlive
        ? '服务运行中，待授权'
        : status.shizukuInstalled
        ? '已安装，服务未运行'
        : '未检测到 Shizuku/Sui';
    final String shizukuBadge = status.shizukuGranted
        ? '已授权'
        : status.shizukuAlive
        ? '待授权'
        : '未就绪';
    final String virtualDesktopText = status.virtualDisplaySupported
        ? '支持后台桌面'
        : status.sdkInt > 0
        ? '仅支持前台操控（Android 14 以下）'
        : '等待系统检测';

    return Column(
      key: AutomationKeys.partnerShieldAdvanced,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        AppCard(
          selection: AppCardSelection.paper,
          inset: AppCardInset.none,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              FolioLine(
                caption: Text(
                  'Shizuku / Sui 特权通道',
                  style: PartnerTypography.cardTitle(
                    tokens,
                    size: PartnerTypography.bodyMedium,
                  ),
                ),
                actions: [
                  AppInfoPill(
                    label: shizukuBadge,
                    tone: status.shizukuGranted
                        ? AppInfoPillTone.success
                        : AppInfoPillTone.warning,
                    compact: true,
                  ),
                  AppPill(
                    key: AutomationKeys.partnerShieldShizukuAction,
                    label: status.shizukuGranted ? '复检授权' : '授权 Shizuku',
                    tone: AppPillTone.filterIdle,
                    onTap: _requestShizuku,
                  ),
                ],
              ),
              const SizedBox(height: AppSpacing.xs),
              Text(
                '$shizukuSummary · $virtualDesktopText',
                style: TextStyle(
                  fontSize: PartnerTypography.bodySmall,
                  color: tokens.textSecondary,
                ),
              ),
              Divider(
                height: AppSpacing.lg,
                thickness: AppSpacing.dividerWidth,
                color: tokens.dividerLine,
              ),
              FolioLine(
                caption: Text(
                  status.writeSecureSettings
                      ? '无障碍自动保活已就绪（防系统回收）'
                      : '授权后可自动修复并保活无障碍服务',
                  style: TextStyle(
                    fontSize: PartnerTypography.caption,
                    color: tokens.textTertiary,
                  ),
                ),
                actions: [
                  AppPill(
                    label: status.writeSecureSettings ? '立即保活' : '开启保活',
                    tone: AppPillTone.filterIdle,
                    onTap: _grantSecureSettings,
                  ),
                ],
              ),
            ],
          ),
        ),
        const SizedBox(height: AppSpacing.sm),
        AppCard(
          selection: AppCardSelection.paper,
          inset: AppCardInset.none,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Text(
                '操控确认策略',
                style: PartnerTypography.cardTitle(
                  tokens,
                  size: PartnerTypography.bodyMedium,
                ),
              ),
              const SizedBox(height: AppSpacing.xs),
              Text(
                '密码框、本应用自身与系统安全设置页始终锁定，不受策略影响。',
                style: TextStyle(
                  fontSize: PartnerTypography.caption,
                  color: tokens.textSecondary,
                ),
              ),
              const SizedBox(height: AppSpacing.md),
              AppSegmentedControl.single(
                minSegmentWidth: folioSegmentWidth(context, const [
                  '每次询问',
                  '单次任务',
                  '自动放行',
                ]),
                key: AutomationKeys.partnerShieldPolicySelector,
                placement: SegmentedPlacement.formField,
                selectedValue: status.policy.wire,
                onValueChanged: (String value) {
                  _updateConfirmPolicy(SafetyConfirmPolicy.parse(value));
                },
                segments: const <SegmentItem<String>>[
                  SegmentItem<String>(value: 'ask', label: '每次询问'),
                  SegmentItem<String>(value: 'task', label: '单次任务'),
                  SegmentItem<String>(value: 'always', label: '自动放行'),
                ],
              ),
            ],
          ),
        ),
        const SizedBox(height: AppSpacing.sm),
        AppCard(
          selection: AppCardSelection.paper,
          inset: AppCardInset.none,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              AppToggle(
                key: AutomationKeys.partnerShieldFinanceToggle,
                showAsListTile: true,
                value: status.financeGuardLocked,
                label: '金融与支付硬拦截',
                subtitle: '默认禁止自动打开或操作银行、支付宝、证券等应用',
                onChanged: _toggleFinanceGuard,
              ),
              Divider(
                height: AppSpacing.dividerWidth,
                thickness: AppSpacing.dividerWidth,
                indent: AppSpacing.dividerIndent,
                endIndent: AppSpacing.dividerIndent,
                color: tokens.dividerLine,
              ),
              AppToggle(
                key: AutomationKeys.partnerShieldSocialToggle,
                showAsListTile: true,
                value: status.socialPerActionConfirm,
                label: '社交应用逐次确认',
                subtitle: '微信、QQ 等发送消息或发布动态前逐次弹窗确认',
                onChanged: _toggleSocialConfirm,
              ),
              Divider(
                height: AppSpacing.dividerWidth,
                thickness: AppSpacing.dividerWidth,
                indent: AppSpacing.dividerIndent,
                endIndent: AppSpacing.dividerIndent,
                color: tokens.dividerLine,
              ),
              AppToggle(
                key: AutomationKeys.partnerShieldShellToggle,
                showAsListTile: true,
                value: status.androidShellEnabled,
                label: '本机命令执行（默认关闭）',
                subtitle: '开启后每次仍弹窗展示命令原文、UID 2000 与超时',
                onChanged: _toggleAndroidShell,
              ),
            ],
          ),
        ),
      ],
    );
  }
}

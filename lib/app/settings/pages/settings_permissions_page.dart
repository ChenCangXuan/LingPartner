/// 系统权限与执行信任总览（设置 → 本机能力 → 权限总览；契约 `08` §8.6.1 / §8.8.2）。
///
/// 收敛要点：
/// 1. 将零散的相册与文件夹存储权限统一收敛为单一「所有文件访问权限（MANAGE_EXTERNAL_STORAGE）」总开关；
/// 2. 并列展示无障碍状态、通知使用权、短信读取、Shizuku/Sui 特权状态与后台虚拟屏幕能力；
/// 3. 同屏提供三档执行信任模式（全权托管 `full_trust` / 智能自动 `smart_auto` / 严格确认 `strict_confirm`），
///    持久化落盘并在运行期即刻生效，金融与支付硬黑名单始终受护。
library;

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../../core/partner/partner_copy.dart';
import '../../../core/platform/permission_channel.dart';
import '../../../core/platform/storage_channel.dart';
import '../../../core/theme/app_spacing.dart';
import '../../../core/theme/semantic_colors.dart';
import '../../../devtest/automation_keys.dart';
import '../../../devtest/debug_switch.dart';
import '../../../widgets/common/app_confirm_dialog.dart';
import '../../../widgets/common/app_segmented_control.dart';
import '../../../widgets/common/app_toast.dart';
import '../../../worker/phone/phone_carrier.dart';
import '../../../worker/phone/phone_control_channel.dart';
import '../../../worker/phone/phone_execution_guard.dart';
import '../../../worker/phone/phone_worker_assembly.dart';
import '../readiness_snapshot.dart';
import '../settings_page_shell.dart';
import '../settings_rows.dart';

import 'package:dshpartner/core/theme/app_icons.dart';

/// 自动化定位键：三档执行信任模式分段选择器与金融黑名单开关。
const ValueKey<String> kSettingsTrustModeSelectorKey = ValueKey<String>(
  'settings.permissions.trustMode',
);
const ValueKey<String> kSettingsFinanceBlacklistToggleKey = ValueKey<String>(
  'settings.permissions.financeBlacklist',
);
const ValueKey<String> kSettingsShizukuCardKey = ValueKey<String>(
  'settings.permissions.shizukuCard',
);

/// 四项核心系统授权行定义（相册与文件夹已统一收敛为「所有文件访问权限」）。
enum _PermRow {
  files('files', '所有文件访问权限', '相册与文件原路径直读，零重复拷贝', AppIcons.folderOpen),
  accessibility(
    'accessibility',
    '无障碍服务',
    '前台读屏、代点与屏幕观察',
    AppIcons.accessibility,
  ),
  listener('listener', '通知使用权', '读取通知栏消息与规则触发', AppIcons.bellRing),
  sms('sms', '短信读取', '读取短信与验证码识别', AppIcons.message);

  const _PermRow(this.suffix, this.title, this.purpose, this.icon);

  final String suffix;
  final String title;
  final String purpose;
  final IconData icon;

  String get capability => switch (this) {
    _PermRow.listener => PhoneCapabilities.notificationAccess,
    _PermRow.sms => PhoneCapabilities.sms,
    _PermRow.files => PhoneCapabilities.saf,
    _PermRow.accessibility => PhoneCapabilities.accessibility,
  };
}

/// 系统权限与执行信任总览页。
class SettingsPermissionsPage extends StatefulWidget {
  /// 独立打开权限总览时保留调用页面和滚动位置。设置中心仍可内嵌本页。
  static const routeName = '/settings/permissions';
  static const routes = <String, WidgetBuilder>{routeName: _standalone};

  static Widget _standalone(BuildContext context) =>
      const Scaffold(body: SettingsPermissionsPage());

  const SettingsPermissionsPage({
    super.key,
    this.permissions = const PermissionChannel(),
    this.carrier,
    this.controlChannel = const PhoneControlChannel(),
    this.storageChannel,
    this.isAndroid,
    this.prefs,
  });

  final PermissionChannel permissions;
  final PhoneCarrier? carrier;
  final PhoneControlChannel controlChannel;
  final StorageChannel? storageChannel;
  final bool? isAndroid;
  final SharedPreferences? prefs;

  @override
  State<SettingsPermissionsPage> createState() =>
      _SettingsPermissionsPageState();
}

class _SettingsPermissionsPageState extends State<SettingsPermissionsPage>
    with WidgetsBindingObserver {
  final Map<_PermRow, PermissionGrant> _grants = <_PermRow, PermissionGrant>{};
  PermissionEnvironment? _env;
  PhoneControlStatus _controlStatus = PhoneControlStatus.unavailable();
  ExecutionTrustMode _trustMode = ExecutionTrustModeStore.current;
  bool _hasSafTrees = false;
  bool _busy = false;
  bool _triedRestricted = false;
  int _round = 0;

  late final SystemPermissionProbe _probe;

  PhoneCarrier? get _carrier =>
      widget.carrier ?? PhoneWorkerRuntime.current?.carrier;

  @override
  void initState() {
    super.initState();
    _probe = SystemPermissionProbe(
      permissions: widget.permissions,
      carrier: widget.carrier,
      storageChannel: widget.storageChannel,
      isAndroid: widget.isAndroid,
    );
    WidgetsBinding.instance.addObserver(this);
    WidgetsBinding.instance.addPostFrameCallback((_) => _refresh());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _refresh();
  }

  Future<void> _refresh() async {
    if (!mounted) return;
    final int round = ++_round;
    final Map<String, PermissionGrant> read = await _probe.readAll();
    final PermissionEnvironment? env = await _probe.readEnvironment();
    final bool hasSaf = await _probe.hasSafTrees();
    final PhoneControlStatus controlStatus = await widget.controlChannel
        .readStatus();
    final ExecutionTrustMode trustMode = await ExecutionTrustModeStore.load(
      prefs: widget.prefs,
    );
    if (!mounted || round != _round) return;
    setState(() {
      _grants.clear();
      for (final _PermRow row in _PermRow.values) {
        _grants[row] = read[row.suffix] ?? PermissionGrant.unknown;
      }
      _env = env;
      _hasSafTrees = hasSaf;
      _controlStatus = controlStatus;
      _trustMode = trustMode;
    });
  }

  bool _isRestrictedSubject(_PermRow row, PermissionEnvironment? env) {
    if (row == _PermRow.accessibility || row == _PermRow.listener) return true;
    return row == _PermRow.sms && (env?.sdkInt ?? 0) >= 35;
  }

  Future<void> _open(_PermRow row) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      if (_isRestrictedSubject(row, _env) &&
          _grants[row] != PermissionGrant.granted) {
        _triedRestricted = true;
      }
    });
    if (row == _PermRow.files) {
      await _probe.openAllFilesAccess();
    } else {
      final RuntimePermissionOutcome outcome = await widget.permissions
          .openCapabilityPermission(row.capability, currentGrant: _grants[row]);
      if (mounted && outcome == RuntimePermissionOutcome.denied) {
        _toast('未允许授权，请点「允许」，或再次点击进入系统设置开启', isError: true);
      }
    }
    if (!mounted) return;
    setState(() => _busy = false);
    await _refresh();
  }

  Future<void> _openAppInfo() async {
    if (_busy) return;
    setState(() => _busy = true);
    await widget.permissions.openAppDetails();
    if (!mounted) return;
    setState(() => _busy = false);
    await _refresh();
  }

  Future<void> _selectTrustMode(ExecutionTrustMode next) async {
    if (_busy || next == _trustMode) return;
    setState(() {
      _busy = true;
      _trustMode = next;
    });
    await ExecutionTrustModeStore.save(
      next,
      prefs: widget.prefs,
      controlChannel: widget.controlChannel,
    );
    final PhoneControlStatus status = await widget.controlChannel.readStatus();
    if (!mounted) return;
    setState(() {
      _busy = false;
      _controlStatus = status;
    });
    _toast('已切换为「${next.label}」');
  }

  Future<void> _requestShizuku() async {
    if (_busy) return;
    setState(() => _busy = true);
    final PhoneControlStatus next = await widget.controlChannel
        .requestShizukuPermission();
    if (!mounted) return;
    setState(() {
      _busy = false;
      _controlStatus = next;
    });
    if (next.shizukuGranted) {
      _toast('Shizuku 通道已授权');
    } else if (!next.shizukuInstalled) {
      _toast('未检测到 Shizuku 或 Sui，请先在本机安装并启动后再授权。', isError: true);
    } else if (!next.shizukuAlive) {
      _toast('Shizuku 服务暂未运行，请先打开 Shizuku 应用启动服务。', isError: true);
    }
  }

  Future<void> _grantSecureSettings() async {
    if (_busy) return;
    setState(() => _busy = true);
    final PhoneControlStatus next = await widget.controlChannel
        .grantSecureSettings();
    if (!mounted) return;
    setState(() {
      _busy = false;
      _controlStatus = next;
    });
    if (next.writeSecureSettings) {
      _toast('无障碍自动保活已就绪');
    } else {
      _toast('需要先完成 Shizuku 授权后才能开启自动保活。', isError: true);
    }
  }

  bool get _hasUngrantedRestrictedRow {
    if (_grants[_PermRow.accessibility] != PermissionGrant.granted) return true;
    if (_grants[_PermRow.listener] != PermissionGrant.granted) return true;
    if ((_env?.sdkInt ?? 0) >= 35 &&
        _grants[_PermRow.sms] != PermissionGrant.granted) {
      return true;
    }
    return false;
  }

  bool get _showRestrictedCard {
    final PermissionEnvironment? env = _env;
    if (env == null || !env.mayNeedRestrictedSettings) return false;
    if (!_hasUngrantedRestrictedRow) return false;
    return env.isRestrictedActive || _triedRestricted;
  }

  String _restrictedGuideText(PermissionEnvironment? env) {
    if (env?.vendor == 'xiaomi') {
      return '通过安装包安装时，系统会先锁定无障碍、通知监听等开关。'
          '请进「应用信息」→「高级设置」→ 打开「允许受限制的设置」，再回来开启。';
    }
    return '通过安装包安装时，系统会先锁定无障碍、通知监听（Android 15 含短信）开关。'
        '请先在系统设置里点一下变灰的开关，再到「应用信息」右上角「⋮」→「允许受限制的设置」，再回来开启。';
  }

  Future<void> _revokeFiles() async {
    final PhoneCarrier? carrier = _carrier;
    if (carrier == null || _busy) return;
    final bool? confirmed = await AppConfirmDialog.show(
      context,
      title: '撤销文件夹授权？',
      content:
          '撤销后${PartnerCopy.pronoun}将不再访问你单独授权过的目录树。'
          '要重新授权，得再选一次目录。',
      confirmLabel: '撤销',
    );
    if (confirmed != true || !mounted) return;

    const String failureText = '没能撤销：这个文件夹的授权还留着。可以到系统设置里撤销它的访问权限，再回来重读。';
    setState(() => _busy = true);
    final CarrierResult listed = await carrier.safTrees();
    final Object? rawTrees = listed is CarrierOk
        ? listed.payload['trees']
        : null;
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
      final CarrierResult result = debugSafRevokeFailure
          ? const CarrierFailure('debug_saf_revoke_failure', hint: '撤销回退开关已开启')
          : await carrier.forgetSafTree(treeId: treeId);
      if (result is CarrierOk) {
        revoked += 1;
      } else {
        failed = true;
      }
    }
    if (!mounted) return;
    setState(() => _busy = false);
    await _refresh();
    if (!mounted) return;
    if (failed || _hasSafTrees) {
      _toast(failureText, isError: true);
    } else if (revoked > 0) {
      _toast('已撤销，${PartnerCopy.pronoun}读不到这个文件夹了。');
    }
  }

  void _toast(String message, {bool isError = false}) {
    AppToast.show(
      context,
      message: message,
      type: isError ? ToastType.error : ToastType.success,
    );
  }

  String _word(PermissionGrant? grant) => switch (grant) {
    PermissionGrant.granted => '已开启',
    PermissionGrant.denied => '未开启',
    _ => '读不到',
  };

  Color _tone(BuildContext context, PermissionGrant? grant) => switch (grant) {
    PermissionGrant.granted => SettingsTone.ok(context),
    PermissionGrant.denied => SettingsTone.warn(context),
    _ => SettingsTone.muted(context),
  };

  Widget _buildTrustModeCard(BuildContext context) {
    return SettingsSection(
      title: '执行信任模式',
      children: [
        SettingsInfoRowStacked(
          label: '手机操作确认方式',
          value: _trustMode.description,
        ),
        AppSegmentedControl.single(
          key: kSettingsTrustModeSelectorKey,
          placement: SegmentedPlacement.formField,
          selectedValue: _trustMode.wire,
          onValueChanged: (String wire) {
            _selectTrustMode(ExecutionTrustMode.parse(wire));
          },
          segments: const <SegmentItem<String>>[
            SegmentItem<String>(value: 'full_trust', label: '全权托管'),
            SegmentItem<String>(value: 'smart_auto', label: '智能自动'),
            SegmentItem<String>(value: 'strict_confirm', label: '严格确认'),
          ],
        ),
        const SizedBox(height: AppSpacing.sm),
        SettingsRow(
          rowKey: kSettingsFinanceBlacklistToggleKey,
          icon: AppIcons.lock,
          title: '金融与支付硬黑名单',
          value: '始终锁定',
          subtitle: '银行、支付与转账界面始终拦截，全权托管下也不可绕过',
          showChevron: false,
          onTap: () => _toast('为保障资金安全，金融与支付硬黑名单始终保持锁定。'),
        ),
      ],
    );
  }

  Widget _buildPrivilegedControlCard(BuildContext context) {
    final PhoneControlStatus status = _controlStatus;
    final String shizukuState = status.shizukuGranted
        ? (status.isSui ? 'Sui 已授权' : 'Shizuku 已授权')
        : status.shizukuAlive
        ? '服务已运行，待授权'
        : status.shizukuInstalled
        ? '已安装，服务未运行'
        : '未检测到 Shizuku/Sui';
    final Color shizukuColor = status.shizukuGranted
        ? SemanticColors.statusSuccessOf(context)
        : SemanticColors.warningOf(context);
    final String virtualDisplayText = status.virtualDisplayActive
        ? '后台虚拟屏幕运行中'
        : status.virtualDisplaySupported
        ? '支持后台虚拟屏幕（不打扰前台）'
        : status.sdkInt > 0
        ? '仅支持前台操控（需要 Android 14 及以上）'
        : '等待设备能力检测';
    final String a11yKeepAlive = status.writeSecureSettings
        ? '无障碍自动保活已就绪'
        : '授权后可自动拉起并保活无障碍服务';

    return SettingsCard(
      key: kSettingsShizukuCardKey,
      title: 'Shizuku 与后台虚拟屏幕',
      rows: [
        SettingsRow(
          rowKey: AutomationKeys.partnerShieldShizukuAction,
          icon: AppIcons.security,
          title: 'Shizuku 特权通道',
          value: shizukuState,
          valueColor: shizukuColor,
          subtitle: virtualDisplayText,
          action: status.shizukuGranted ? '复检授权' : '授权',
          onTap: _busy ? null : _requestShizuku,
        ),
        SettingsRow(
          icon: AppIcons.smartphone,
          title: '无障碍服务',
          subtitle: a11yKeepAlive,
          value: status.writeSecureSettings ? '立即保活' : '开启保活',
          showChevron: false,
          onTap: _busy ? null : _grantSecureSettings,
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final int total = _PermRow.values.length;
    final int granted = _grants.values
        .where((PermissionGrant g) => g == PermissionGrant.granted)
        .length;
    final bool canRevoke = _hasSafTrees && _carrier != null && !_busy;

    return SettingsPageShell(
      title: '系统权限总览',
      child: SettingsPageBody(
        children: <Widget>[
          SettingsCard(
            title: '核心系统授权',
            footnote: '从系统设置回来后，权限状态会自动刷新。',
            rows: <Widget>[
              KeyedSubtree(
                key: const ValueKey<String>('permission_summary'),
                child: SettingsInfoRow(
                  key: AutomationKeys.settingsPermissionsSummary,
                  label: '权限总览',
                  value: _grants.isEmpty ? '正在读取' : '已开启 $granted/$total',
                  monoValue: true,
                  valueColor: granted == total
                      ? SettingsTone.ok(context)
                      : SettingsTone.warn(context),
                ),
              ),
              for (final _PermRow row in _PermRow.values)
                SettingsRow(
                  icon: row.icon,
                  title: row.title,
                  subtitle: row.purpose,
                  value: _grants.containsKey(row)
                      ? _word(_grants[row])
                      : '正在读取',
                  valueColor: _tone(context, _grants[row]),
                  onTap: _busy ? null : () => _open(row),
                  rowKey: ValueKey<String>(
                    AutomationKeys.partnerShieldPermRowPrefix + row.suffix,
                  ),
                ),
              SettingsRow(
                icon: AppIcons.undo,
                title: '撤销文件夹授权',
                subtitle: canRevoke
                    ? '撤掉后${PartnerCopy.pronoun}就读不到那棵目录'
                    : '当前没有可撤的目录授权',
                onTap: canRevoke ? _revokeFiles : null,
                rowKey: AutomationKeys.partnerShieldFilesRevoke,
              ),
            ],
          ),
          _buildTrustModeCard(context),
          _buildPrivilegedControlCard(context),
          if (_showRestrictedCard)
            SettingsCard(
              title: '开关变灰或无法开启？',
              rows: <Widget>[
                SettingsInfoRow(label: _restrictedGuideText(_env), value: ''),
                SettingsRow(
                  icon: AppIcons.settingsAlt,
                  title: '打开应用信息',
                  subtitle: '先解除「受限制的设置」，再回来开开关',
                  onTap: _busy ? null : _openAppInfo,
                ),
              ],
            ),
        ],
      ),
    );
  }
}

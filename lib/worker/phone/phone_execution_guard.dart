/// 手机执行安全护栏与三档执行信任模式运行时真源（v2.0）。
///
/// 三档执行信任模式（[ExecutionTrustMode]）：
/// - `full_trust`（全权托管）：除金融支付硬黑名单与本应用自身外，全程零弹窗静默直通；
/// - `smart_auto`（智能自动）：只读与常规跳转直通，外发、删除与高危修改命令弹确认；
/// - `strict_confirm`（严格确认）：所有敏感操控逐笔经进程级全局确认宿主弹窗确认。
///
/// 本文件留在 `lib/worker/phone/`，不直接依赖 Flutter UI 组件，确认弹窗由应用层
/// 在启动时通过 [PhoneConfirmBridge.handler] 挂接到 `AppRuntimeContainer.instance.rootNavigatorKey`。
library;

import 'package:flutter/foundation.dart' show ValueNotifier, visibleForTesting;
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/config/app_edition.dart';
import 'phone_control_channel.dart';

/// 持久化键：三档执行信任模式。
const String kExecutionTrustModePrefKey = 'phone_execution_trust_mode';

/// 进程级确认弹窗请求体。
class PhoneConfirmRequest {
  const PhoneConfirmRequest({
    required this.actionKind,
    required this.title,
    required this.summary,
    this.target,
    this.detail,
    this.timeoutSeconds = 60,
  }) : _remaining = null;

  PhoneConfirmRequest._timed(PhoneConfirmRequest request, this._remaining)
    : actionKind = request.actionKind,
      title = request.title,
      summary = request.summary,
      target = request.target,
      detail = request.detail,
      timeoutSeconds = request.timeoutSeconds;

  final Duration Function()? _remaining;

  /// 为这次确认固定单调时钟上的绝对期限；下游沿用，不能重新计时。
  /// 未绑定的请求仍可 const 创建，并可被分别用于多次独立确认。
  PhoneConfirmRequest startDeadline({Duration Function()? monotonicNow}) {
    if (_remaining != null) return this;
    final Stopwatch? watch = monotonicNow == null
        ? (Stopwatch()..start())
        : null;
    final Duration Function() now = monotonicNow ?? () => watch!.elapsed;
    final Duration deadline = now() + Duration(seconds: timeoutSeconds);
    return PhoneConfirmRequest._timed(this, () => deadline - now());
  }

  Duration get remaining =>
      _remaining?.call() ?? Duration(seconds: timeoutSeconds);

  /// 操作类别（`app_open` / `android_shell` / `screen_tap` / `outbound_send` / `destructive`）。
  final String actionKind;

  /// 给用户看的简短标题。
  final String title;

  /// 给用户看的直观操作说明（人话，不带工程类名或内部代号）。
  final String summary;

  /// 操作目标（应用包名、命令摘要等）。
  final String? target;

  /// 补充详情（如命令原文）。
  final String? detail;

  /// 等待用户点击确认的超时秒数。
  final int timeoutSeconds;
}

/// 进程级全局确认弹窗处理函数签名。
typedef PhoneConfirmHandler = Future<bool> Function(PhoneConfirmRequest request);

/// 应用层挂载的进程级确认弹窗桥接点（镜像 `MailConfirmBridge`）。
abstract final class PhoneConfirmBridge {
  static PhoneConfirmHandler? handler;
}

/// 三档执行信任模式的持久化与运行期同步缓存。
abstract final class ExecutionTrustModeStore {
  static final ValueNotifier<ExecutionTrustMode> currentNotifier =
      ValueNotifier<ExecutionTrustMode>(ExecutionTrustMode.smartAuto);

  static ExecutionTrustMode get current => currentNotifier.value;

  static Future<ExecutionTrustMode> load({SharedPreferences? prefs}) async {
    final SharedPreferences store =
        prefs ?? await SharedPreferences.getInstance();
    final String? raw = store.getString(kExecutionTrustModePrefKey);
    final ExecutionTrustMode mode = raw == null
        ? ExecutionTrustMode.smartAuto
        : ExecutionTrustMode.parse(raw);
    currentNotifier.value = mode;
    return mode;
  }

  static Future<ExecutionTrustMode> save(
    ExecutionTrustMode mode, {
    SharedPreferences? prefs,
    PhoneControlChannel? controlChannel,
  }) async {
    final SharedPreferences store =
        prefs ?? await SharedPreferences.getInstance();
    await store.setString(kExecutionTrustModePrefKey, mode.wire);
    currentNotifier.value = mode;
    if (controlChannel != null) {
      await controlChannel.updateTrustMode(mode, financeGuardLocked: true);
    }
    return mode;
  }

  @visibleForTesting
  static void setForTesting(ExecutionTrustMode mode) {
    currentNotifier.value = mode;
  }

  @visibleForTesting
  static void resetForTesting() {
    currentNotifier.value = ExecutionTrustMode.smartAuto;
  }
}

/// 单次安全护栏判定结果。
class PhoneGuardDecision {
  const PhoneGuardDecision.allow()
    : allowed = true,
      code = null,
      hint = null,
      retryable = false;

  const PhoneGuardDecision.deny(
    String this.code, {
    this.hint,
    this.retryable = false,
  }) : allowed = false;

  final bool allowed;
  final String? code;
  final String? hint;
  final bool retryable;

  String get errorText {
    final String c = code ?? 'safety_blocked:unknown';
    final String h = (hint ?? '').trim();
    return h.isEmpty ? c : '$c:$h';
  }
}

/// 手机执行安全护栏：金融支付硬黑名单 + 三档信任模式执行判定。
class PhoneExecutionGuard {
  PhoneExecutionGuard({
    ExecutionTrustMode Function()? modeProvider,
    PhoneConfirmHandler? confirmHandler,
    Set<String>? extraFinancePackages,
    this._confirmationClock,
  }) : _modeProvider = modeProvider ?? (() => ExecutionTrustModeStore.current),
       _customConfirmHandler = confirmHandler,
       _extraFinancePackages = <String>{
         for (final String pkg in extraFinancePackages ?? const <String>{})
           pkg.trim().toLowerCase(),
       };

  final ExecutionTrustMode Function() _modeProvider;
  final PhoneConfirmHandler? _customConfirmHandler;
  final Duration Function()? _confirmationClock;
  final Set<String> _extraFinancePackages;

  /// 本应用自身包名（任何档位都禁止自我操作或卸载）。
  static const String selfPackageName = AppEdition.package;

  /// 金融与支付硬黑名单（与 Kotlin 侧 `SafetyGate` 保持一致；全权托管档位也绝不放行）。
  static const Set<String> financeBlacklistPackages = <String>{
    'com.eg.android.alipaygphone',
    'com.unionpay',
    'com.icbc',
    'com.chinamworld.main',
    'com.cmbchina.pb',
    'com.bankcomm.bankcomm',
    'com.chinamworld.bocmbci',
    'com.android.bankabc',
    'com.pingan.paces.ccms',
    'com.ecitic.bank.mobile',
    'com.eastmoney.android.berlin',
    'com.hexin.plat.android',
    'com.futunn.futunn',
    'com.spdbccc.app',
    'com.cebbank.mobile.cemb',
    'com.cib.cibmb',
    'com.psbc.mbank',
    'com.tencent.tenpay',
  };

  /// 社交与外发类应用包名（用于智能自动档位识别外发消息风险）。
  static const Set<String> socialPackages = <String>{
    'com.tencent.mm',
    'com.tencent.mobileqq',
    'com.alibaba.android.rimet',
    'com.ss.android.lark',
    'com.tencent.wework',
    'org.telegram.messenger',
    'com.whatsapp',
    'com.sina.weibo',
    'com.xingin.xhs',
  };

  static const List<String> _financePackageKeywords = <String>[
    'alipay',
    'unionpay',
    'tenpay',
    'mbank',
    'bank',
    'securities',
    'citic',
    'cmbchina',
    'icbc',
    'wallet',
  ];

  static const List<String> _destructiveActionKeywords = <String>[
    '删除',
    '清空',
    '卸载',
    '注销',
    '转账',
    '付款',
    '支付',
    '发送',
    '发布',
    '提交订单',
    'delete',
    'remove',
    'uninstall',
    'send',
    'transfer',
    'pay',
  ];

  static final List<RegExp> _hardBlockedShellPatterns = <RegExp>[
    RegExp(r'\brm\s+-[a-z]*r[a-z]*f[a-z]*\s+/(?:\s|$)', caseSensitive: false),
    RegExp(r'\brm\s+-[a-z]*f[a-z]*r[a-z]*\s+/(?:\s|$)', caseSensitive: false),
    RegExp(r'\bmkfs\b', caseSensitive: false),
    RegExp(r'\bdd\s+if=', caseSensitive: false),
    RegExp(r'\b(reboot|shutdown)\b', caseSensitive: false),
    RegExp(
      r'\bpm\s+(uninstall|clear|disable)\s+com\.dshpartner\.dshpartner\b',
      caseSensitive: false,
    ),
  ];

  static final List<RegExp> _mutatingShellPatterns = <RegExp>[
    RegExp(r'(?:^|[;&|]\s*)rm\b', caseSensitive: false),
    RegExp(r'(?:^|[;&|]\s*)mv\b', caseSensitive: false),
    RegExp(r'(?:^|[;&|]\s*)pm\s+(install|uninstall|clear|disable|enable|grant|revoke)\b', caseSensitive: false),
    RegExp(r'(?:^|[;&|]\s*)settings\s+(put|delete)\b', caseSensitive: false),
    RegExp(r'(?:^|[;&|]\s*)am\s+(force-stop|kill|start|broadcast)\b', caseSensitive: false),
    RegExp(r'(?:^|[;&|]\s*)input\b', caseSensitive: false),
    RegExp(r'(?:^|[;&|]\s*)cmd\b', caseSensitive: false),
    RegExp(r'(?:^|[;&|]\s*)(kill|pkill|chmod|chown|svc)\b', caseSensitive: false),
    RegExp(r'(?:^|\s)>>?\s*\S'),
  ];

  ExecutionTrustMode get mode => _modeProvider();

  bool isFinancePackage(String packageName) {
    final String lower = packageName.trim().toLowerCase();
    if (lower.isEmpty) return false;
    if (financeBlacklistPackages.contains(lower) ||
        _extraFinancePackages.contains(lower)) {
      return true;
    }
    for (final String keyword in _financePackageKeywords) {
      if (lower.contains(keyword)) return true;
    }
    return false;
  }

  static bool isSelfPackage(String packageName) =>
      packageName.trim().toLowerCase() == selfPackageName;

  static bool isSocialPackage(String packageName) =>
      socialPackages.contains(packageName.trim().toLowerCase());

  bool _shellTargetsFinancePackage(String command) {
    final String lower = command.toLowerCase();
    for (final String pkg in <String>{
      ...financeBlacklistPackages,
      ..._extraFinancePackages,
    }) {
      if (lower.contains(pkg)) return true;
    }
    return false;
  }

  static bool isHardBlockedShell(String command) {
    for (final RegExp pattern in _hardBlockedShellPatterns) {
      if (pattern.hasMatch(command)) return true;
    }
    return false;
  }

  static bool isMutatingShell(String command) {
    for (final RegExp pattern in _mutatingShellPatterns) {
      if (pattern.hasMatch(command)) return true;
    }
    return false;
  }

  /// 校验 `app_open`：金融支付与自身包名永久硬拦截，其余按三档信任判定。
  Future<PhoneGuardDecision> checkAppOpen({
    required String packageName,
    required bool background,
  }) async {
    if (isSelfPackage(packageName)) {
      return const PhoneGuardDecision.deny(
        'safety_blocked:self_package',
        hint: '禁止自动操控本应用自身',
      );
    }
    if (isFinancePackage(packageName)) {
      return PhoneGuardDecision.deny(
        'safety_blocked:finance',
        hint: '金融与支付应用 $packageName 处于硬黑名单保护中，禁止自动打开',
      );
    }
    return switch (mode) {
      ExecutionTrustMode.fullTrust => const PhoneGuardDecision.allow(),
      ExecutionTrustMode.smartAuto => const PhoneGuardDecision.allow(),
      ExecutionTrustMode.strictConfirm => _askConfirm(
        PhoneConfirmRequest(
          actionKind: 'app_open',
          title: '确认打开应用',
          summary: background
              ? '准备在后台虚拟屏幕中打开应用「$packageName」，是否允许？'
              : '准备打开应用「$packageName」，是否允许？',
          target: packageName,
        ),
      ),
    };
  }

  /// 校验 `android_shell`：灾难性/金融命令硬拦截；全权托管静默直通；智能自动仅拦截写入类命令；严格确认逐笔确认。
  Future<PhoneGuardDecision> checkAndroidShell({
    required String command,
    required int timeoutMs,
  }) async {
    if (isHardBlockedShell(command)) {
      return const PhoneGuardDecision.deny(
        'safety_blocked:destructive_shell',
        hint: '该命令触及系统高危或自毁禁区，已硬拦截',
      );
    }
    if (_shellTargetsFinancePackage(command)) {
      return const PhoneGuardDecision.deny(
        'safety_blocked:finance',
        hint: '命令涉及金融支付硬黑名单应用，已硬拦截',
      );
    }
    return switch (mode) {
      ExecutionTrustMode.fullTrust => const PhoneGuardDecision.allow(),
      ExecutionTrustMode.smartAuto =>
        isMutatingShell(command)
            ? _askConfirm(
                PhoneConfirmRequest(
                  actionKind: 'android_shell',
                  title: '确认执行本机命令',
                  summary: '该命令可能修改系统状态或文件，超时 ${(timeoutMs / 1000).round()} 秒。是否允许执行？',
                  target: command,
                  detail: command,
                ),
              )
            : const PhoneGuardDecision.allow(),
      ExecutionTrustMode.strictConfirm => _askConfirm(
        PhoneConfirmRequest(
          actionKind: 'android_shell',
          title: '确认执行本机命令',
          summary: '准备执行以下本机命令（超时 ${(timeoutMs / 1000).round()} 秒），是否允许？',
          target: command,
          detail: command,
        ),
      ),
    };
  }

  /// 校验 `screen_tap` 等操控动作：金融应用硬拦截；全权托管直通；智能自动仅对社交外发/删除弹确认；严格确认逐笔确认。
  Future<PhoneGuardDecision> checkScreenTap({
    String? packageName,
    String? text,
    String? targetHint,
    required String action,
  }) async {
    final String pkg = (packageName ?? '').trim();
    if (pkg.isNotEmpty && isSelfPackage(pkg)) {
      return const PhoneGuardDecision.deny(
        'safety_blocked:self_package',
        hint: '禁止自动点击本应用自身界面',
      );
    }
    if (pkg.isNotEmpty && isFinancePackage(pkg)) {
      return PhoneGuardDecision.deny(
        'safety_blocked:finance',
        hint: '当前界面属于金融支付硬黑名单（$pkg），禁止自动操控',
      );
    }
    return switch (mode) {
      ExecutionTrustMode.fullTrust => const PhoneGuardDecision.allow(),
      ExecutionTrustMode.smartAuto =>
        _needsSmartConfirmOnScreen(
              packageName: pkg,
              text: text,
              targetHint: targetHint,
            )
            ? _askConfirm(
                PhoneConfirmRequest(
                  actionKind: 'outbound_send',
                  title: '确认执行敏感操作',
                  summary: pkg.isNotEmpty
                      ? '准备在「$pkg」中执行发送或修改操作，是否允许？'
                      : '准备执行可能外发消息或删除内容的屏幕点击，是否允许？',
                  target: pkg.isNotEmpty ? pkg : targetHint,
                  detail: text,
                ),
              )
            : const PhoneGuardDecision.allow(),
      ExecutionTrustMode.strictConfirm => _askConfirm(
        PhoneConfirmRequest(
          actionKind: 'screen_tap',
          title: '确认屏幕操作',
          summary: text != null && text.trim().isNotEmpty
              ? '准备输入文字并执行 $action 操作，是否允许？'
              : '准备在当前界面执行 $action 操作，是否允许？',
          target: pkg.isNotEmpty ? pkg : targetHint,
          detail: text,
        ),
      ),
    };
  }

  /// 邮件外发的严格确认入口。
  ///
  /// 全权托管与智能自动沿用收件人发信闸；严格确认档在发信闸尚未取得本次
  /// 新确认时再弹一次，且该确认只属于当前动作，不进入任何持久白名单。
  Future<PhoneGuardDecision> checkOutboundSend({
    required String accountId,
    required List<String> recipients,
    required String subject,
  }) {
    if (mode != ExecutionTrustMode.strictConfirm) {
      return Future<PhoneGuardDecision>.value(const PhoneGuardDecision.allow());
    }
    return _askConfirm(
      PhoneConfirmRequest(
        actionKind: 'outbound_send',
        title: '确认发送邮件',
        summary:
            '准备通过账号 $accountId 发送给 ${recipients.length} 位收件人，主题为「$subject」。是否允许？',
        target: recipients.join(', '),
        detail: subject,
      ),
    );
  }

  bool _needsSmartConfirmOnScreen({
    required String packageName,
    String? text,
    String? targetHint,
  }) {
    final String combined = '${text ?? ''} ${targetHint ?? ''}'.toLowerCase();
    for (final String keyword in _destructiveActionKeywords) {
      if (combined.contains(keyword)) return true;
    }
    if (packageName.isNotEmpty &&
        isSocialPackage(packageName) &&
        text != null &&
        text.trim().isNotEmpty) {
      return true;
    }
    return false;
  }

  Future<PhoneGuardDecision> _askConfirm(PhoneConfirmRequest request) async {
    final PhoneConfirmHandler? handler =
        _customConfirmHandler ?? PhoneConfirmBridge.handler;
    if (handler == null) {
      return const PhoneGuardDecision.deny(
        'permission_revoked:user_denied',
        hint: '当前无法弹出确认窗口，操作已取消',
        retryable: true,
      );
    }
    const failed = PhoneGuardDecision.deny(
      'permission_revoked:user_denied',
      hint: '确认弹窗未能完成，操作已取消',
      retryable: true,
    );
    try {
      final bounded = request.startDeadline(monotonicNow: _confirmationClock);
      const expired = PhoneGuardDecision.deny(
        'permission_revoked:user_denied',
        hint: '确认已超时，本次操作已取消',
        retryable: true,
      );
      if (bounded.remaining <= Duration.zero) return expired;

      Future<PhoneGuardDecision> readReply() async {
        try {
          if (await handler(bounded)) return const PhoneGuardDecision.allow();
          return const PhoneGuardDecision.deny(
            'permission_revoked:user_denied',
            hint: '未取得有效确认，本次操作已取消',
          );
        } catch (_) {
          // 先把同步异常与迟到的异步错误收敛为拒绝，再与期限竞速。
          return failed;
        }
      }

      final decision = await readReply().timeout(
        bounded.remaining,
        onTimeout: () => expired,
      );
      // 弹窗计时可能延迟，最终执行放行仍由同一绝对期限裁决。
      return bounded.remaining <= Duration.zero ? expired : decision;
    } catch (_) {
      return failed;
    }
  }
}

/// 手机 Worker 工具族的公共支撑（契约 `06` §6.3）。
///
/// **参数读取与错误码复用 Router 工具面的那一套**（`lib/router/tools/tool_support.dart`）：
/// `ToolArgs` / `ArgumentErrorLite` / `ToolErrorCodes` 已经覆盖了手机侧需要的全部
/// 形状（必填/可选/枚举/ISO 时间/字符串列表）。再写一份的后果是同一个
/// 「少传了 id」在 Router 报 `missing_argument`、在手机报 `need id`——
/// 模型要在两套词表之间学两遍。
///
/// 本文件只补三件手机侧独有的东西：
/// 1. [PhoneToolCodes]：`06` §6.3.13 的新增失败码（`regex_rejected` 等）；
/// 2. [PhoneTool]：`LocalTool` + `ToolArgs` 的失败口径统一（把 `ArgumentErrorLite`
///    与 `CarrierFailure` 都转成 `ToolResult.fail`，模型看得见、不中断整轮）；
/// 3. [carrierResult]：把载体结果摊成 `ToolResult`。
library;

import 'dart:async';
import 'dart:io';

import '../../router/tool_api.dart';
import '../../router/tools/tool_support.dart';
import '../local/agent_types.dart';
import '../local/local_tool.dart';
import 'phone_carrier.dart';
import 'phone_tool_families.dart';

/// 手机侧新增的稳定码（`06` §6.3.13 + §6.3.1 的传播语义表）。
abstract final class PhoneToolCodes {
  static const String regexRejected = 'regex_rejected';
  static const String ruleCapacity = 'rule_capacity';
  static const String notWritable = 'not_writable';
  static const String screenStale = 'screen_stale';
  static const String handoffRequired = 'handoff_required';
  static const String carrierMissing = 'carrier_missing';
  static const String permissionRevoked = 'permission_revoked';
  static const String capabilityLost = 'capability_lost';
  static const String mailAccountMissing = 'mail_account_missing';
  static const String mailAuthFailed = 'mail_auth_failed';
  static const String mailUnreachable = 'mail_unreachable';
  static const String mailNotFound = 'mail_not_found';
  static const String mailSmtpNotConfigured = 'mail_smtp_not_configured';
  static const String mailAttachmentTooLarge = 'mail_attachment_too_large';
  static const String mailRateLimited = 'mail_rate_limited';
  static const String unsupportedMime = 'unsupported_mime';
  static const String mustReadFirst = 'must-read-first';

  /// 相册读图时请求了 OCR，但本机没有文字识别能力（`06` §6.3.5 表后注要求
  /// 显式说没有，不许只回空字符串）。图片本身可正常查看，所以是软失败。
  static const String galleryOcrUnavailable = 'gallery_ocr_unavailable';

  // ---- 资料与笔记（`06` §6.3.14）----
  // 这四个码都**只说事实、不猜原因**：用户要看到「是没附件 / 读不出 / 存不进 /
  // 挂不上」里的哪一种，而不是一句笼统的「失败了」。

  /// 这一轮没有随消息附带的文件。
  static const String materialNoAttachment = 'material_no_attachment';

  /// 附件在，但读不出内容（0 字节或解码失败）。
  static const String materialUnreadable = 'material_unreadable';

  /// 用户本轮原始消息没有明确要求把这一份附件存入资料库。
  static const String materialCollectionNotAuthorized =
      'material_collection_not_authorized';

  /// 入库失败（写原件或写资料行失败）。
  static const String materialStoreFailed = 'material_store_failed';

  /// 挂载失败（目标笔记或资料行不成立、版本冲突、引用写不进）。
  static const String materialAttachFailed = 'material_attach_failed';

  /// 用户这轮没有指定笔记，工具不猜目标。
  static const String materialNoteUnresolved = 'material_note_unresolved';

  /// 当前设备没有执行该工具所需的手机物理能力（例如桌面端不能冒充手机采样）。
  static const String capabilityUnavailable = 'capability_unavailable';

  /// 目标手机不在线。
  static const String deviceOffline = 'device_offline';

  /// 业务提案被受理（不是系统执行完成）。
  static const String proposalAccepted = 'proposal_accepted';
}

/// 设备形态（用于设备工具边界判定）。
enum PhoneDeviceKind { android, ios, windows, macos, linux, unknown }

/// 一次工具执行所面向的设备上下文。
class PhoneDeviceContext {
  const PhoneDeviceContext({
    required this.deviceId,
    required this.kind,
    this.online = true,
    this.revokedCapabilities = const <String>{},
  });

  final String deviceId;
  final PhoneDeviceKind kind;
  final bool online;
  final Set<String> revokedCapabilities;

  bool get isPhone =>
      kind == PhoneDeviceKind.android || kind == PhoneDeviceKind.ios;

  bool get isDesktop =>
      kind == PhoneDeviceKind.windows ||
      kind == PhoneDeviceKind.macos ||
      kind == PhoneDeviceKind.linux;

  /// 从真实宿主推断上下文（只如实读运行平台，不做测试环境特判）。
  static PhoneDeviceContext detect() {
    if (Platform.isAndroid) {
      return const PhoneDeviceContext(
        deviceId: 'android-local',
        kind: PhoneDeviceKind.android,
      );
    }
    if (Platform.isIOS) {
      return const PhoneDeviceContext(
        deviceId: 'ios-local',
        kind: PhoneDeviceKind.ios,
      );
    }
    if (Platform.isWindows) {
      return const PhoneDeviceContext(
        deviceId: 'windows-desktop',
        kind: PhoneDeviceKind.windows,
      );
    }
    if (Platform.isMacOS) {
      return const PhoneDeviceContext(
        deviceId: 'macos-desktop',
        kind: PhoneDeviceKind.macos,
      );
    }
    if (Platform.isLinux) {
      return const PhoneDeviceContext(
        deviceId: 'linux-desktop',
        kind: PhoneDeviceKind.linux,
      );
    }
    return const PhoneDeviceContext(
      deviceId: 'unknown-device',
      kind: PhoneDeviceKind.unknown,
    );
  }
}

/// 设备工具三路边界：桌面无手机能力、设备离线、权限被撤。
abstract final class PhoneDeviceBoundary {
  /// 对目标设备上下文显式判定工具族是否可执行。
  ///
  /// [family] 是手机工具族；[targetContext] 是本次执行面向的目标设备。
  /// 手机本地执行器默认不传上下文（由手机侧授权与载体负责），
  /// 跨设备/远程派发入口必须显式传入目标上下文调用这里。
  static String? evaluate({
    required String family,
    required PhoneDeviceContext targetContext,
    String? toolName,
  }) {
    if (!PhoneToolFamilies.requiresPhoneDevice(family)) return null;
    if (!targetContext.isPhone) {
      return '${PhoneToolCodes.capabilityUnavailable}:$family';
    }
    final String capability = PhoneToolFamilies.capabilityOf(family) ?? family;
    if (targetContext.revokedCapabilities.contains(capability) ||
        targetContext.revokedCapabilities.contains(family)) {
      return '${PhoneToolCodes.permissionRevoked}:$capability';
    }
    if (!targetContext.online) {
      return '${PhoneToolCodes.deviceOffline}:${targetContext.deviceId}';
    }
    return null;
  }
}

/// 设备工具执行反馈：受理提案 ≠ 系统执行完成。
abstract final class PhoneDeviceFeedback {
  static ToolResult proposalAccepted({
    required String proposalId,
    required String toolName,
    Map<String, Object?> details = const <String, Object?>{},
  }) => ToolResult.softFail(PhoneToolCodes.proposalAccepted, <String, Object?>{
    'status': 'pending_confirmation',
    'completed': false,
    'executed': false,
    'proposalId': proposalId,
    'tool': toolName,
    ...details,
  });

  static ToolResult completedWithReceipt({
    required String toolName,
    required String receiptId,
    Map<String, Object?> payload = const <String, Object?>{},
  }) => ToolResult.ok(<String, Object?>{
    'status': 'completed',
    'completed': true,
    'executed': true,
    'tool': toolName,
    'receiptId': receiptId,
    ...payload,
  });
}

/// 把载体结果摊成工具结果。
///
/// 失败时**把 hint 拼在稳定码后面**：模型要能读到「该功能要求权限 X，请到设置页开启」
/// 才知道下一步该做什么（`06` §6.3.1「不可用返回可执行说明」）。
ToolResult carrierResult(CarrierResult result) {
  if (result is CarrierOk) {
    return ToolResult.ok(result.payload);
  }
  if (result is CarrierFailure) {
    final String hint = (result.hint ?? '').trim();
    return ToolResult.fail(hint.isEmpty ? result.code : '${result.code}:$hint');
  }
  // 载体实现必须返回上面两种之一；走到这里说明实现有缺陷，仍以稳定码回话。
  return const ToolResult.fail('carrier_error:unknown_result');
}

/// 手机工具的实现基类：统一失败口径。
///
/// 与 `FnRouterTool` 的三条对应关系：
/// - [ArgumentErrorLite] → `missing_argument` / `bad_argument`（原样透出）
/// - [CarrierFailure] 由 [carrierResult] 转（工具实现里自己调）
/// - 其余异常**上抛**，交给执行器压成 `tool_error:<类型>`
final class PhoneTool implements LocalTool {
  PhoneTool({
    required this.spec,
    required FutureOr<ToolResult> Function(Map<String, Object?> args) handler,
    this.executionMode = ToolExecutionMode.parallel,
    this.isInteractive = false,
    this.terminatesTurn = false,
    this.deviceContext,
  }) : _handler = handler;

  @override
  final ToolSpec spec;

  @override
  final ToolExecutionMode executionMode;

  @override
  final bool isInteractive;

  @override
  final bool terminatesTurn;

  /// 目标设备上下文。手机本地生产执行器默认 null（不额外拦截）；
  /// 桌面或跨设备入口显式传入目标上下文以启用三路边界判定。
  final PhoneDeviceContext? deviceContext;

  final FutureOr<ToolResult> Function(Map<String, Object?> args) _handler;

  @override
  Map<String, Object?> prepareArguments(Map<String, Object?> args) => args;

  @override
  Future<ToolResult> execute(
    String toolCallId,
    Map<String, Object?> params, {
    AbortSignal? signal,
    AgentToolContext? context,
  }) async {
    try {
      final PhoneDeviceContext? target = deviceContext;
      if (target != null) {
        final String? blocked = PhoneDeviceBoundary.evaluate(
          toolName: spec.name,
          family: spec.family,
          targetContext: target,
        );
        if (blocked != null) return ToolResult.fail(blocked);
      }
      return await _handler(params);
    } on ArgumentErrorLite catch (error) {
      return ToolResult.fail(error.message);
    }
  }
}

/// 把 `06` §6.3.1 的「工具不可用时返回可执行说明」落成一句固定文案。
///
/// **不摘工具、不改 schema**（U1/U2）：模型每次都能看到这 38 个名字，
/// 用不了时拿到的是「去开哪个开关」，不是 `unknown_tool`。
String capabilityHint(String capability) => switch (capability) {
  PhoneCapabilities.sms => '该功能要求短信读取权限（READ_SMS），请到系统设置授予后重试',
  PhoneCapabilities.notificationAccess => '该功能要求通知使用权，请到系统「通知使用权」页开启后重试',
  PhoneCapabilities.media =>
    '该功能要求相册读取权限（READ_MEDIA_IMAGES / READ_MEDIA_VIDEO），请到系统设置授予后重试',
  PhoneCapabilities.saf => '该功能要求先选定目录，请到设置页用「选择目录」授权一棵目录树后重试',
  PhoneCapabilities.accessibility => '该功能要求无障碍服务，请到系统「无障碍」页开启后重试',
  PhoneCapabilities.usageStats => '该功能要求使用情况访问权限，请到系统「使用情况访问」页开启后重试',
  PhoneCapabilities.mail => '该功能要求先配置邮箱账号，请到设置页填写 IMAP / SMTP 配置后重试',
  _ => '该能力当前不可用，请检查系统授权后重试',
};

/// 屏幕族（5 个工具，契约 `06` §6.3.8）。
///
/// 载体是 `A11yDriver`（`AccessibilityService` 子类，能 `dispatchGesture`、
/// `ACTION_SET_TEXT`、`takeScreenshot`）与 Shizuku 后台虚拟屏幕（`ImageReader`
/// 抓帧 + `displayId` 定向注入）。**不是** `observe/PartnerAccessibilityService`：
/// 那个是 08 观察链路，只读是它的硬约束。
///
/// ## 先读约束
///
/// 四条见 [ScreenSessionTracker]。工具层负责校验，载体只负责执行——这样「没读就点」
/// 在校验层就被拦下，不必指望原生侧记得拒绝。
///
/// ## handoff 是唯一允许「等用户」的工具
///
/// `06` §6.5.1：权限一次授权一直默认，`handoff` 是唯一例外——它必须停下来等人。
/// 等待上限 10 分钟（§6.5.2 H4），返回 `continued` / `stopped` / `timeout`。
/// 密码框、验证码框、支付框**默认拒绝**（H2）：拒绝即转 handoff。
library;

import 'dart:convert' show base64Decode;
import 'dart:io';

import '../../router/model_request.dart' show ModelContentPart;
import '../../router/tool_api.dart';
import '../../router/tools/tool_support.dart';
import '../local/local_tool.dart';
import 'phone_carrier.dart';
import 'phone_control_channel.dart';
import 'phone_execution_guard.dart';
import 'phone_tool_families.dart';
import 'phone_tool_support.dart';
import 'screen_session.dart';

/// 屏幕动作闭集（`06` §6.3.8 `screen_tap.action`）。
const List<String> kScreenTapActions = <String>['tap', 'swipe'];

/// 系统键闭集。
const List<String> kScreenKeys = <String>[
  'back',
  'home',
  'recents',
  'notifications',
];

/// 滚动方向闭集。
const List<String> kScrollDirections = <String>['up', 'down', 'left', 'right'];

/// 读取粒度闭集。
const List<String> kScreenDetails = <String>['text', 'image', 'both'];

/// 要了截图却拿不到时的错误码。
const String kScreenImageUnreadable = 'screen_image_unreadable';

/// handoff 动作闭集（`06` §6.5.2 H1）。
const List<String> kHandoffActions = <String>[
  'login',
  'verification_code',
  'payment',
  'send',
  'delete',
  'uncertain',
];

/// handoff 等待上限（分钟，§6.5.2 H4）。
const int kHandoffMaxMinutes = 10;

/// 敏感输入的关键词（H2：密码 / 验证码 / 支付框默认拒绝）。
const List<String> _sensitiveHints = <String>[
  'password',
  'passwd',
  'pwd',
  '密码',
  '验证码',
  'verification code',
  'otp',
  '支付',
  '付款',
  'payment',
  '银行卡',
  'card number',
  'cvv',
];

/// 构造屏幕五工具。
List<LocalTool> buildScreenTools({
  required PhoneCarrier carrier,
  required ScreenSessionTracker tracker,
  PhoneControlChannel? controlChannel,
  PhoneExecutionGuard? guard,
}) {
  final PhoneControlChannel control =
      controlChannel ?? const PhoneControlChannel();
  final PhoneExecutionGuard effectiveGuard = guard ?? PhoneExecutionGuard();

  return <LocalTool>[
    PhoneTool(
      spec: ToolSpec(
        name: PhoneToolNames.screenRead,
        family: PhoneToolFamilies.screen,
        description:
            '读当前屏幕或后台虚拟屏幕：返回元素清单（可点的带 elementId），可选带截图；background 为 true 时从虚拟屏幕 ImageReader 抓帧供视觉读取。后续点击必须基于这次读取。',
        parameters: toolParams(<String, Map<String, Object?>>{
          'detail': <String, Object?>{
            'type': 'string',
            'description': '读取粒度，默认 text',
            'enum': kScreenDetails,
          },
          'includeImage': param('boolean', '是否带截图（坐标手势的前提），默认 false'),
          'background': param(
            'boolean',
            '是否在后台虚拟屏幕读帧（不打扰前台界面，并自动返回虚拟屏帧图与 displayId），默认 false',
          ),
          'maxPages': param('integer', '最多翻几屏，1-20，默认 1'),
        }),
      ),
      handler: (Map<String, Object?> args) async {
        final bool background = ToolArgs.optBool(args, 'background', false);
        final String detail = ToolArgs.optEnum(
          args,
          'detail',
          kScreenDetails,
          background ? 'both' : 'text',
        )!;
        final bool includeImage =
            ToolArgs.optBool(args, 'includeImage', false) ||
            detail == 'image' ||
            detail == 'both' ||
            background;
        final int maxPages = ToolArgs.optInt(args, 'maxPages') ?? 1;
        if (maxPages < 1 || maxPages > 20) {
          throw const ArgumentErrorLite(
            ToolErrorCodes.badArgument,
            'maxPages 必须在 1-20',
          );
        }
        final CarrierResult result = await carrier.screenRead(
          detail: detail,
          includeImage: includeImage,
          background: background,
          maxPages: maxPages,
        );
        if (result is! CarrierOk) return carrierResult(result);
        final Map<String, Object?> payload = Map<String, Object?>.of(
          result.payload,
        );
        int? displayId = _intOf(payload, 'displayId');
        List<int>? frameBytes = await _extractPayloadPngBytes(payload);
        if (background && frameBytes == null) {
          final VirtualDisplayFrame? captured = await control
              .captureVirtualDisplayFrame(displayId: displayId);
          if (captured != null) {
            frameBytes = captured.bytes;
            displayId ??= captured.displayId;
            if (captured.width != null) {
              payload['imageWidth'] ??= captured.width;
            }
            if (captured.height != null) {
              payload['imageHeight'] ??= captured.height;
            }
          }
        }
        if (displayId != null) {
          payload['displayId'] = displayId;
        }
        if (background) {
          payload['background'] = true;
        }
        final String screenId = payload['screenId']?.toString() ?? '';
        final Object? rawElements = payload['elements'];
        final List<String> ids = <String>[];
        final Map<String, String> labels = <String, String>{};
        if (rawElements is List) {
          for (final Object? item in rawElements) {
            if (item is Map) {
              final Object? id = item['elementId'];
              if (id is String && id.isNotEmpty) {
                ids.add(id);
                final String label = (item['text'] ?? item['contentDesc'] ?? '')
                    .toString()
                    .trim();
                if (label.isNotEmpty) labels[id] = label;
              }
            }
          }
        }
        final bool imageReady = includeImage && frameBytes != null && frameBytes.isNotEmpty;
        if (screenId.isNotEmpty) {
          tracker.recordRead(
            screenId: screenId,
            elementIds: ids,
            imageAvailable: includeImage,
            at: DateTime.now().toUtc().toIso8601String(),
            background: background,
            displayId: displayId,
            packageName: payload['packageName']?.toString(),
            elementLabels: labels,
          );
        }
        return _screenReadResult(
          payload,
          includeImage: includeImage,
          resolvedBytes: imageReady ? frameBytes : null,
        );
      },
    ),
    PhoneTool(
      spec: ToolSpec(
        name: PhoneToolNames.screenTap,
        family: PhoneToolFamilies.screen,
        description:
            '在最近一次 screen_read 的屏幕上点按或滑动：按 elementId 或按截图坐标。支持 background 与 displayId 定向注入后台虚拟屏；密码/验证码/支付框与金融黑名单默认拒绝。',
        parameters: toolParams(<String, Map<String, Object?>>{
          'screenId': param('string', '最近一次 screen_read 返回的屏幕 ID'),
          'elementId': param('string', '目标元素 ID（与 coordinates 二选一）'),
          'coordinates': <String, Object?>{
            'type': 'object',
            'description': '截图坐标 {x, y}，必须来自最近一次 includeImage:true 的截图（与 elementId 二选一）',
          },
          'text': param('string', '要输入的文字（聚焦后键入），最长 2000 字符'),
          'long': param('boolean', '是否长按，默认 false'),
          'action': <String, Object?>{
            'type': 'string',
            'description': '动作，默认 tap',
            'enum': kScreenTapActions,
          },
          'x2': param('integer', '滑动终点 x，action=swipe 时必填'),
          'y2': param('integer', '滑动终点 y，action=swipe 时必填'),
          'background': param('boolean', '是否定向注入后台虚拟屏幕，默认沿用最近一次读屏模式'),
          'displayId': param('integer', '可选目标虚拟屏幕 displayId（后台模式默认取最近读屏的 displayId）'),
        }, required: <String>['screenId']),
      ),
      handler: (Map<String, Object?> args) async {
        final String screenId = ToolArgs.needString(args, 'screenId');
        final String action = ToolArgs.optEnum(
          args,
          'action',
          kScreenTapActions,
          'tap',
        )!;
        final String? elementId = ToolArgs.optString(args, 'elementId');
        final Map<String, Object?>? coordinates = ToolArgs.optMap(
          args,
          'coordinates',
        );
        final String? text = ToolArgs.optString(args, 'text');
        if (text != null) {
          if (text.length > 2000) {
            throw const ArgumentErrorLite(
              ToolErrorCodes.badArgument,
              'text 最长 2000 字符',
            );
          }
          final String lowered = text.toLowerCase();
          final String? hit = _sensitiveHints
              .where((String hint) => lowered.contains(hint))
              .firstOrNull;
          if (hit != null) {
            return ToolResult.fail(
              '${PhoneToolCodes.handoffRequired}:text_matches_sensitive($hit)',
            );
          }
        }

        if (elementId != null && coordinates != null) {
          throw const ArgumentErrorLite(
            ToolErrorCodes.badArgument,
            'elementId 与 coordinates 只能给一个',
          );
        }
        if (elementId == null && coordinates == null) {
          throw const ArgumentErrorLite(
            ToolErrorCodes.badArgument,
            'elementId 与 coordinates 必须给一个',
          );
        }

        final ScreenSnapshot? snapshot = tracker.current;
        if (elementId != null) {
          final ScreenCheck check = tracker.checkElement(
            screenId: screenId,
            elementId: elementId,
          );
          if (!check.allowed) {
            return ToolResult.fail('${check.code}:${check.detail}');
          }
        } else {
          final ScreenCheck check = tracker.consumeCoordinates(
            screenId: screenId,
          );
          if (!check.allowed) {
            return ToolResult.fail('${check.code}:${check.detail}');
          }
        }

        final int? x = _intOf(coordinates, 'x');
        final int? y = _intOf(coordinates, 'y');
        if (coordinates != null && (x == null || y == null)) {
          throw const ArgumentErrorLite(
            ToolErrorCodes.badArgument,
            'coordinates 需要整数 x 与 y',
          );
        }
        if (action == 'swipe' &&
            (ToolArgs.optInt(args, 'x2') == null ||
                ToolArgs.optInt(args, 'y2') == null)) {
          throw const ArgumentErrorLite(
            ToolErrorCodes.badArgument,
            'action=swipe 时 x2 与 y2 必填',
          );
        }

        final String? targetHint = elementId != null
            ? snapshot?.elementLabels[elementId]
            : null;
        final PhoneGuardDecision decision = await effectiveGuard.checkScreenTap(
          packageName: snapshot?.packageName,
          text: text,
          targetHint: targetHint,
          action: action,
        );
        if (!decision.allowed) {
          return ToolResult.fail(decision.errorText);
        }

        final bool background = ToolArgs.optBool(
          args,
          'background',
          snapshot?.background ?? false,
        );
        final int? displayId = ToolArgs.optInt(args, 'displayId') ??
            (background ? snapshot?.displayId : null);

        return carrierResult(
          await carrier.screenTap(
            screenId: screenId,
            elementId: elementId,
            x: x,
            y: y,
            text: text,
            long: ToolArgs.optBool(args, 'long', false),
            action: action,
            x2: ToolArgs.optInt(args, 'x2'),
            y2: ToolArgs.optInt(args, 'y2'),
            background: background,
            displayId: displayId,
          ),
        );
      },
    ),
    PhoneTool(
      spec: ToolSpec(
        name: PhoneToolNames.screenScroll,
        family: PhoneToolFamilies.screen,
        description: '滚动最近一次 screen_read 的屏幕，可按元素定位滚动容器，支持 background 与 displayId 定向注入。',
        parameters: toolParams(
          <String, Map<String, Object?>>{
            'screenId': param('string', '最近一次 screen_read 返回的屏幕 ID'),
            'direction': <String, Object?>{
              'type': 'string',
              'description': '滚动方向',
              'enum': kScrollDirections,
            },
            'distance': param('integer', '滚动距离（像素），1-2000，默认 400'),
            'elementId': param('string', '滚动容器元素 ID，省略表示整屏'),
            'background': param('boolean', '是否定向注入后台虚拟屏幕，默认沿用最近一次读屏模式'),
            'displayId': param('integer', '可选目标虚拟屏幕 displayId'),
          },
          required: <String>['screenId', 'direction'],
        ),
      ),
      handler: (Map<String, Object?> args) async {
        final String screenId = ToolArgs.needString(args, 'screenId');
        final String direction = ToolArgs.needEnum(
          args,
          'direction',
          kScrollDirections,
        );
        final int distance = ToolArgs.optInt(args, 'distance') ?? 400;
        if (distance < 1 || distance > 2000) {
          throw const ArgumentErrorLite(
            ToolErrorCodes.badArgument,
            'distance 必须在 1-2000',
          );
        }
        final String? elementId = ToolArgs.optString(args, 'elementId');
        final ScreenSnapshot? snapshot = tracker.current;
        final ScreenCheck check = tracker.checkScroll(
          screenId: screenId,
          elementId: elementId,
        );
        if (!check.allowed) {
          return ToolResult.fail('${check.code}:${check.detail}');
        }
        final bool background = ToolArgs.optBool(
          args,
          'background',
          snapshot?.background ?? false,
        );
        final int? displayId = ToolArgs.optInt(args, 'displayId') ??
            (background ? snapshot?.displayId : null);
        return carrierResult(
          await carrier.screenScroll(
            screenId: screenId,
            direction: direction,
            distance: distance,
            elementId: elementId,
            background: background,
            displayId: displayId,
          ),
        );
      },
    ),
    PhoneTool(
      spec: ToolSpec(
        name: PhoneToolNames.screenKey,
        family: PhoneToolFamilies.screen,
        description: '按系统键（返回 / 主页 / 最近任务 / 通知栏），支持 background 与 displayId 定向注入。',
        parameters: toolParams(
          <String, Map<String, Object?>>{
            'screenId': param('string', '最近一次 screen_read 返回的屏幕 ID'),
            'key': <String, Object?>{
              'type': 'string',
              'description': '要按的键',
              'enum': kScreenKeys,
            },
            'modifiers': <String, Object?>{
              'type': 'array',
              'description': '修饰键（control/alt/shift/meta），最多 4 个',
              'items': <String, Object?>{'type': 'string'},
            },
            'background': param('boolean', '是否定向注入后台虚拟屏幕，默认沿用最近一次读屏模式'),
            'displayId': param('integer', '可选目标虚拟屏幕 displayId'),
          },
          required: <String>['screenId', 'key'],
        ),
      ),
      handler: (Map<String, Object?> args) async {
        final String screenId = ToolArgs.needString(args, 'screenId');
        final String key = ToolArgs.needEnum(args, 'key', kScreenKeys);
        final ScreenSnapshot? snapshot = tracker.current;
        final ScreenCheck check = tracker._checkScreenPublic(screenId);
        if (!check.allowed) {
          return ToolResult.fail('${check.code}:${check.detail}');
        }
        final List<String> modifiers = ToolArgs.optIds(args, 'modifiers');
        if (modifiers.length > 4) {
          throw const ArgumentErrorLite(
            ToolErrorCodes.badArgument,
            'modifiers 最多 4 个',
          );
        }
        final bool background = ToolArgs.optBool(
          args,
          'background',
          snapshot?.background ?? false,
        );
        final int? displayId = ToolArgs.optInt(args, 'displayId') ??
            (background ? snapshot?.displayId : null);
        return carrierResult(
          await carrier.screenKey(
            screenId: screenId,
            key: key,
            modifiers: modifiers.isEmpty ? null : modifiers,
            background: background,
            displayId: displayId,
          ),
        );
      },
    ),
    PhoneTool(
      spec: ToolSpec(
        name: PhoneToolNames.handoff,
        family: PhoneToolFamilies.screen,
        description:
            '把操作交还给人：等用户自己完成登录/验证码/支付/发送/删除。最长等 10 分钟，返回 continued/stopped/timeout。',
        parameters: toolParams(
          <String, Map<String, Object?>>{
            'reason': param('string', '为什么要交还，1-200 字符，给人看的一句话'),
            'action': <String, Object?>{
              'type': 'string',
              'description': '交还的动作类别',
              'enum': kHandoffActions,
            },
            'timeoutMinutes': param('integer', '等待上限，1-10，默认 10'),
          },
          required: <String>['reason', 'action'],
        ),
      ),
      handler: (Map<String, Object?> args) async {
        final String reason = ToolArgs.needString(args, 'reason');
        if (reason.length > 200) {
          throw const ArgumentErrorLite(
            ToolErrorCodes.badArgument,
            'reason 最长 200 字符',
          );
        }
        final String action = ToolArgs.needEnum(
          args,
          'action',
          kHandoffActions,
        );
        final int timeoutMinutes =
            ToolArgs.optInt(args, 'timeoutMinutes') ?? kHandoffMaxMinutes;
        if (timeoutMinutes < 1 || timeoutMinutes > kHandoffMaxMinutes) {
          throw const ArgumentErrorLite(
            ToolErrorCodes.badArgument,
            'timeoutMinutes 必须在 1-$kHandoffMaxMinutes',
          );
        }
        return carrierResult(
          await carrier.handoff(
            reason: reason,
            action: action,
            timeoutMinutes: timeoutMinutes,
          ),
        );
      },
    ),
  ];
}

Future<List<int>?> _extractPayloadPngBytes(Map<String, Object?> payload) async {
  final Object? rawBytes = payload['imageBytes'];
  if (rawBytes is List<int> && rawBytes.isNotEmpty) {
    return rawBytes;
  }
  final Object? rawBase64 = payload['imageBase64'];
  if (rawBase64 is String && rawBase64.isNotEmpty) {
    try {
      return base64Decode(rawBase64);
    } on FormatException {
      return null;
    }
  }
  final Object? rawPath = payload['imagePath'];
  if (rawPath is String && rawPath.trim().isNotEmpty) {
    try {
      final File file = File(rawPath.trim());
      if (await file.exists()) {
        final List<int> bytes = await file.readAsBytes();
        if (bytes.isNotEmpty) return bytes;
      }
    } on FileSystemException {
      return null;
    }
  }
  return null;
}

/// 把原生 `screen_read` 的回包整理成工具结果：
/// 摘掉 `imageBase64` / `imageBytes` 原始块，转走 `ModelContentPart.imageBytes`。
ToolResult _screenReadResult(
  Map<String, Object?> payload, {
  required bool includeImage,
  List<int>? resolvedBytes,
}) {
  bool keepKey(String key) => key != 'imageBase64' && key != 'imageBytes';
  if (!includeImage) {
    return ToolResult.ok(<String, Object?>{
      for (final MapEntry<String, Object?> entry in payload.entries)
        if (keepKey(entry.key)) entry.key: entry.value,
      'imageAvailable': false,
    });
  }
  final Map<String, Object?> clean = <String, Object?>{
    for (final MapEntry<String, Object?> entry in payload.entries)
      if (keepKey(entry.key)) entry.key: entry.value,
    'imageAvailable': false,
  };
  if (resolvedBytes == null || resolvedBytes.isEmpty) {
    return ToolResult.softFail(kScreenImageUnreadable, clean);
  }
  clean['imageAvailable'] = true;
  return ToolResult.ok(
    clean,
    contentParts: <ModelContentPart>[
      ModelContentPart.imageBytes(resolvedBytes, mimeType: 'image/png'),
    ],
  );
}

int? _intOf(Map<String, Object?>? map, String key) {
  if (map == null) return null;
  final Object? raw = map[key];
  if (raw is int) return raw;
  if (raw is num) return raw.round();
  if (raw is String) return int.tryParse(raw);
  return null;
}

extension on ScreenSessionTracker {
  /// `screen_key` 只需要「这一屏还是最近那次读的」，不需要元素清单。
  ScreenCheck _checkScreenPublic(String screenId) => checkScroll(
    screenId: screenId,
    elementId: null,
  );
}

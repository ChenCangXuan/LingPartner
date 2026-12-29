/// 进程级手机执行确认弹窗宿主（挂接于 `AppRuntimeContainer.instance.rootNavigatorKey`）。
///
/// 无论用户当前停留在清单、日历、记录、设置还是对话页，只要手机端工具处于
/// `strict_confirm` 或命中 `smart_auto` 高风险外发/删除动作，本宿主均通过根导航
/// 弹出统一的 [AppConfirmDialog]，确保正常响应、绝不假死。
library;

import 'dart:async';

import 'package:flutter/material.dart';

import '../../core/accessibility/motion_helper.dart';
import '../../core/extensions/context_extension.dart';
import '../../core/logging/app_logger.dart';
import '../../core/theme/partner_theme.dart';
import '../../widgets/common/app_confirm_dialog.dart';
import '../../widgets/common/common_copy.dart';
import '../../worker/phone/phone_execution_guard.dart';

/// 自动化定位键（供单测与设备走查定位全局确认弹窗）。
const ValueKey<String> kPhoneConfirmDialogRootKey = ValueKey<String>(
  'phone.confirm.dialog',
);
const ValueKey<String> kPhoneConfirmDialogAcceptKey = ValueKey<String>(
  'phone.confirm.dialog.accept',
);
const ValueKey<String> kPhoneConfirmDialogCancelKey = ValueKey<String>(
  'phone.confirm.dialog.cancel',
);

/// 只持有本次确认自己的路由；超时不对导航栈顶执行 pop。
Future<bool> showPhoneConfirmDialog(
  BuildContext context,
  PhoneConfirmRequest request,
) async {
  RawDialogRoute<bool>? ownedRoute;
  void removeOwnedRoute({bool retry = true}) {
    final route = ownedRoute;
    final navigator = route?.navigator;
    if (route != null &&
        navigator != null &&
        navigator.mounted &&
        route.isActive) {
      try {
        navigator.removeRoute(route, false);
      } catch (_) {
        // 如果导航正在收尾，只在解锁后重试一次，并重新检查归属。
        if (retry) scheduleMicrotask(() => removeOwnedRoute(retry: false));
      }
    }
  }

  try {
    final bounded = request.startDeadline();
    if (!_canPresent(context) || bounded.remaining <= Duration.zero) {
      return false;
    }
    final navigator = Navigator.maybeOf(context, rootNavigator: true);
    final l10n = Localizations.of<MaterialLocalizations>(
      context,
      MaterialLocalizations,
    );
    if (navigator == null ||
        !navigator.mounted ||
        navigator.overlay == null ||
        l10n == null) {
      return false;
    }
    final destructive = bounded.actionKind == 'destructive';
    final body = _formatBody(bounded);
    bool explicitlyAccepted = false;
    late final RawDialogRoute<bool> route;
    route = RawDialogRoute<bool>(
      barrierDismissible: true,
      barrierLabel: l10n.modalBarrierDismissLabel,
      barrierColor: context.tokenColors.surfaceBase.withValues(alpha: 0.6),
      transitionDuration: MotionHelper.functionalDuration(
        context,
        PartnerTheme.medium,
      ),
      transitionBuilder: (context, animation, secondaryAnimation, child) {
        final curvedAnimation = CurvedAnimation(
          parent: animation,
          curve: MotionHelper.effectiveCurve(context, Curves.easeOut),
        );
        return FadeTransition(
          opacity: curvedAnimation,
          child: ScaleTransition(
            scale: Tween<double>(
              begin: MotionHelper.shouldReduceMotion(context) ? 1.0 : 0.95,
              end: 1.0,
            ).animate(curvedAnimation),
            child: child,
          ),
        );
      },
      pageBuilder: (context, animation, secondaryAnimation) => AppConfirmDialog(
        title: bounded.title,
        content: destructive ? '$body\n${CommonCopy.irreversible}' : body,
        confirmLabel: '确认执行',
        cancelLabel: '取消',
        destructive: destructive,
        irreversible: destructive,
        rootKey: kPhoneConfirmDialogRootKey,
        confirmKey: kPhoneConfirmDialogAcceptKey,
        cancelKey: kPhoneConfirmDialogCancelKey,
        onCancel: () {
          if (route.isCurrent) {
            navigator.pop(false);
          } else {
            removeOwnedRoute();
          }
        },
        onConfirm: () {
          if (!route.isCurrent ||
              !_canPresent(context) ||
              bounded.remaining <= Duration.zero) {
            removeOwnedRoute();
            return;
          }
          explicitlyAccepted = true;
          navigator.pop(true);
        },
      ),
    );
    ownedRoute = route;
    final result =
        await Future.any<bool?>([
          navigator.push(route),
          // 根导航销毁可能只 dispose 路由，不会产生普通的 pop 结果。
          route.completed,
        ]).timeout(
          bounded.remaining,
          onTimeout: () {
            removeOwnedRoute();
            return false;
          },
        );
    return result == true &&
        explicitlyAccepted &&
        context.mounted &&
        _canPresent(context) &&
        bounded.remaining > Duration.zero;
  } catch (_) {
    // 发送期间失去导航树等异常，不把失败变成一次同意。
    removeOwnedRoute();
    return false;
  }
}

bool _canPresent(BuildContext context) {
  if (!context.mounted) return false;
  final state = WidgetsBinding.instance.lifecycleState;
  return state == null || state == AppLifecycleState.resumed;
}

String _formatBody(PhoneConfirmRequest request) {
  final StringBuffer buffer = StringBuffer(request.summary);
  final String target = (request.target ?? '').trim();
  final String detail = (request.detail ?? '').trim();
  if (target.isNotEmpty && target != detail) {
    buffer.write('\n\n操作目标：$target');
  }
  if (detail.isNotEmpty) {
    final String clipped = detail.length <= 240
        ? detail
        : '${detail.substring(0, 240)}…';
    buffer.write('\n\n详细内容：\n$clipped');
  }
  buffer.write('\n\n${request.timeoutSeconds} 秒内不确认，这次就不执行。');
  return buffer.toString();
}

/// 将进程级确认桥接至 [navigatorKey] 对应的根导航树。
///
/// 拿不到根导航上下文时（如应用未完成首帧或树已销毁）诚实返回 `false`，绝不绕过确认。
PhoneConfirmHandler phoneConfirmHandlerFrom(
  GlobalKey<NavigatorState> navigatorKey,
) {
  return (PhoneConfirmRequest request) async {
    final BuildContext? context = navigatorKey.currentContext;
    if (context == null) {
      AppLogger.instance.w(
        '全局执行确认弹窗未弹出：拿不到根导航上下文，本次操作按拒绝处理',
        tag: LogTag.ui,
      );
      return false;
    }
    return showPhoneConfirmDialog(context, request);
  };
}

/// 将原生 `dshpartner/phone_control` 上行确认参数映射为 [PhoneConfirmRequest]。
PhoneConfirmRequest phoneConfirmRequestFromNativeMap(
  Map<String, Object?> args,
) {
  final String actionKind =
      args['actionKind']?.toString().trim().isNotEmpty == true
      ? args['actionKind']!.toString().trim()
      : (args['command'] != null ? 'android_shell' : 'app_open');
  final String? command = args['command']?.toString().trim();
  final String? packageName = args['packageName']?.toString().trim();
  final String title = args['title']?.toString().trim().isNotEmpty == true
      ? args['title']!.toString().trim()
      : (command != null ? '确认执行本机命令' : '确认继续操作');
  final String summary = args['summary']?.toString().trim().isNotEmpty == true
      ? args['summary']!.toString().trim()
      : (command != null
          ? '即将执行以下本机命令。'
          : '即将执行一项手机操作。');
  final int timeoutSeconds =
      ((args['timeoutMs'] as num?)?.toInt() ?? 60000) ~/ 1000;
  return PhoneConfirmRequest(
    actionKind: actionKind,
    title: title,
    summary: summary,
    target: packageName ?? command,
    detail: command ?? args['detail']?.toString(),
    // 原生请求剩余不足一秒时直接拒绝，不能把短期限延长至默认值。
    timeoutSeconds: timeoutSeconds.clamp(0, 300),
  );
}

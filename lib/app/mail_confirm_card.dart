/// 新收件人确认卡（契约 `06` §6.3.9 S3）。
///
/// 为什么落在 `lib/app/`：**判定**留在 worker 侧
/// （`lib/worker/phone/mail_accounts.dart::PersistentMailRecipientGate.check`），
/// 本文件只回答「怎么问用户」这一件 App 层的事。worker 层不许 import Flutter，
/// 所以闸那只留一个 `MailConfirmBridge.handler` 挂钩，这里把挂钩登记进去，
/// 并把卡画出来。
///
/// 两个导出物分工：
/// - [showMailConfirmCard]：给定一棵能弹浮层的 context，弹卡并交出用户决定；
/// - [mailConfirmHandlerFrom]：生产登记用的工厂——App 启动时把
///   `rootNavigatorKey` 交进来，拿不到 context 时**如实拒绝**。
///
/// 为什么 `null` 必须当拒绝：用户没作答就退出这条路由时，
/// `AppConfirmDialog.show` 交回的是 `null`（真实通道是系统返回键；
/// 蒙层那条路当前不可达，见下）。把 `null` 读成「没回答」→ 闸既拿不到
/// true 也拿不到 false，语义就塌了；读成「同意」则等于绕过整道闸
/// （S3 要拦的正是「没问就发」）。
///
/// 点卡片外空白处可关闭：`AppConfirmDialog` 的卡片本体由 `Center` + `Padding`
/// 收在屏幕中间，装饰盒不再铺满全屏，蒙层收得到指针事件。
library;

import 'package:flutter/widgets.dart';

import '../core/logging/app_logger.dart';
import '../devtest/automation_keys.dart';
import '../widgets/common/app_confirm_dialog.dart';
import '../worker/phone/mail_accounts.dart'
    show MailConfirmHandler, MailConfirmPrompt;

/// 弹出新收件人确认卡，返回用户是否确认发送。
///
/// 只做一件事：把 [MailConfirmPrompt] 翻译成用户读得懂的一张卡，
/// 再把 `Future<bool?>` 收敛成 `bool`（`null` = 拒绝）。
Future<bool> showMailConfirmCard(
  BuildContext context,
  MailConfirmPrompt prompt,
) async {
  final bool? approved = await AppConfirmDialog.show(
    context,
    title: '这次要发给新地址',
    content: _cardBody(prompt),
    confirmLabel: '发送并记住地址',
    cancelLabel: '这次不发',
    rootKey: AutomationKeys.mailConfirmCard,
    confirmKey: AutomationKeys.mailConfirmCardConfirm,
    cancelKey: AutomationKeys.mailConfirmCardCancel,
  );
  return approved == true;
}

/// 卡片正文：逐个列出本次新增地址，说清「确认之后不再问」，给出等待上限。
///
/// 地址已由闸去重、小写，这里原样列出——**不做任何裁剪**：用户要确认的正是
/// 「这次会发给谁」，少列一个地址就等于让用户替未列出的地址背书。
/// 不写主题与正文：卡片的用途只是「谁是收件人」。
String _cardBody(MailConfirmPrompt prompt) {
  final StringBuffer body = StringBuffer('发给：');
  for (final String address in prompt.newRecipients) {
    body.write('\n$address');
  }
  body
    ..write('\n\n确认之后，这些地址以后再发不再问。')
    ..write('\n${prompt.timeoutMinutes} 分钟内不确认，这次就不发。');
  return body.toString();
}

/// 生产登记：把「弹卡」接到 [navigatorKey] 当前那棵树上。
///
/// 拿不到 context 只有三种可能——App 还没起、在后台、树已拆。此时**必须**
/// 返回 `false`：返回 `true` 等于绕过整道闸（S3 要拦的正是「没问就发」）。
///
/// 警告只记原因，**不记地址、主题、正文**（`09` 证据纪律：日志不得输出用户
/// 内容）。因此这一行在排查里的用处是「卡没弹」这一事实本身，而不是发给谁。
MailConfirmHandler mailConfirmHandlerFrom(
  GlobalKey<NavigatorState> navigatorKey,
) {
  return (MailConfirmPrompt prompt) async {
    final BuildContext? context = navigatorKey.currentContext;
    if (context == null) {
      AppLogger.instance.w(
        '新收件人确认卡未弹：拿不到根导航 context，本次发信按拒绝处理',
        tag: LogTag.ui,
      );
      return false;
    }
    return showMailConfirmCard(context, prompt);
  };
}

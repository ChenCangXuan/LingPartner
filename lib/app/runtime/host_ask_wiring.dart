/// 宿主提问的通知 / 收件箱 / 通知点击旁路装配（W4 问题 B）。
///
/// 本文件是装配层：只把已有协调层、通知服务、收件箱和待处理页接起来，
/// 不改宿主连接桥，也不另造第二份待答状态。宿主桥在连接建立后才出现，
/// 由连接装配层登记到协调层；这里按当前桥读条目，不使用定时轮询。
library;

import 'dart:async';

import 'package:flutter/material.dart' show BuildContext, MaterialPageRoute;
import 'package:flutter_local_notifications/flutter_local_notifications.dart'
    show NotificationResponse;

import '../../remote/host_ask_bridge.dart'
    show
        HostAskAnswer,
        HostAskBridge,
        HostAskEntry,
        HostAskOption,
        HostAskQuestion,
        HostAskSubmitResult;
import '../../remote/host_ask_lifecycle.dart'
    show
        HostAskCoordination,
        HostAskLifecycleEvent,
        HostAskLifecycleKind,
        HostAskSource;
import '../../router/attention_inbox.dart' show AttentionInbox;
import '../../router/tools/domain_ports.dart' show DomainFailure;
import '../../router/tools/host_question_ports.dart'
    show HostAskPendingView, HostQuestionAuthorizer, HostQuestionPorts;
import '../../router/tools/host_question_port_impl.dart'
    show HostQuestionPortImpl;
import '../../router/event_batch.dart' show AttentionKind;
import '../../services/notification/host_ask_notifier.dart'
    show HostAskNotifier;
import '../../services/notification/notification_service.dart'
    show NotificationService, NotificationTapCallback;
import '../../ui/host_ask_inbox_page.dart' show HostAskInboxPage;
import 'app_runtime_container.dart' show AppRuntimeContainer;
import 'host_ask_authority.dart' show HostAskAuthority;
import 'remote_session_bootstrap.dart' show globalHostAskBridge;

/// 通知点击与终态同步的安装器。
class HostAskWiring {
  HostAskWiring._();

  static bool _installed = false;
  static NotificationService? _service;
  static NotificationTapCallback? _previousTap;
  static NotificationTapCallback? _installedTap;
  static StreamSubscription<List<HostAskEntry>>? _entriesSub;
  static StreamSubscription<HostAskLifecycleEvent>? _lifecycleSub;
  static HostAskBridge? Function()? _bridgeProvider;

  /// 幂等安装；重复调用直接返回。
  ///
  /// [notificationService] 必须传启动链上已经装了「更新安装」点击链的那个实例，
  /// 否则通知点击的链式接管会挂到另一份服务上。
  static Future<void> install({
    NotificationService? notificationService,
    HostAskBridge? Function()? bridgeProvider,
    HostQuestionAuthorizer? hostQuestionAuthorizer,
  }) async {
    if (_installed) return;
    _installed = true;
    _bridgeProvider = bridgeProvider;

    final NotificationService service =
        notificationService ?? NotificationService();
    _service = service;
    final HostAskNotifier notifier = HostAskNotifier(service: service);

    _entriesSub = HostAskCoordination.instance.entries.listen((
      List<HostAskEntry> entries,
    ) {
      unawaited(notifier.syncPending(entries));
    });
    _lifecycleSub = HostAskCoordination.instance.lifecycle.listen(
      (HostAskLifecycleEvent event) => _onLifecycle(event, notifier),
    );

    _previousTap = service.onNotificationTap;
    _bindNotificationTap(
      service,
      onTap: (NotificationResponse response) {
        _onNotificationTap(response);
      },
    );

    rebind();

    HostQuestionPorts.install(
      HostQuestionPortImpl(
        snapshot: () => _bridge()?.entries ?? const <HostAskEntry>[],
        submitter: _submitGlobalHostAsk,
        authorize: hostQuestionAuthorizer ?? _authorizeAssignedHostQuestion,
      ),
    );
  }

  /// 宿主桥建立 / 重建后补接协调层。
  ///
  /// 启动期 install 早于宿主连接时桥还不存在；连接装配层建立桥后会直接
  /// 登记协调层，这里保留幂等补接入口，协调层按桥实例去重。
  static void rebind() {
    final HostAskBridge? bridge = _bridge();
    if (bridge == null) return;
    HostAskCoordination.instance.registerBridge(bridge);
  }

  /// 测试收尾用：撤销订阅并还原通知点击链。
  static Future<void> dispose() async {
    if (!_installed) return;
    final NotificationService? service = _service;
    if (service != null &&
        identical(service.onNotificationTap, _installedTap)) {
      service.onNotificationTap = _previousTap;
    }
    await _entriesSub?.cancel();
    await _lifecycleSub?.cancel();
    _entriesSub = null;
    _lifecycleSub = null;
    _bridgeProvider = null;
    _previousTap = null;
    _installedTap = null;
    _service = null;
    HostQuestionPorts.reset();
    _installed = false;
  }

  static HostAskBridge? _bridge() {
    final HostAskBridge? Function()? provider = _bridgeProvider;
    return provider == null ? globalHostAskBridge : provider();
  }

  static Future<HostAskSubmitResult> _submitGlobalHostAsk(
    String eventId,
    HostAskEntry expectedEntry,
    List<HostAskAnswer> answers,
    String? label,
  ) async {
    final HostAskBridge? bridge = _bridge();
    if (bridge == null) throw const DomainFailure('no_port:T8');
    return bridge.submit(
      eventId,
      expectedEntry: expectedEntry,
      answers: answers,
      answeredLabel: label,
    );
  }

  /// 只认当前连接、当前伙伴和当前任次下仍运行的远程委托。
  ///
  /// 线索只取同电脑的会话镜像，旧端、异机镜像、占位行和其他伙伴均拒绝。
  static Future<bool> _authorizeAssignedHostQuestion(
    HostAskPendingView view,
    List<HostAskQuestion> questions,
  ) async {
    if (!_validHostQuestion(view, questions)) return false;
    final HostAskBridge? bridge = _bridge();
    if (bridge == null || !identical(view.origin?.bridge, bridge)) return false;
    try {
      final admission = HostAskAuthority.instance.admission(
        sessionId: view.sessionId,
        origin: view.origin,
        requireManaged: true,
      );
      final bool allowed = await admission.verify();
      if (!allowed || !admission.stillAuthorized) return false;
      view.authorizationStillValid = () => admission.stillAuthorized;
      return true;
    } on Object {
      return false;
    }
  }

  static bool _validHostQuestion(
    HostAskPendingView view,
    List<HostAskQuestion> questions,
  ) {
    if (view.kind != 'question' ||
        view.eventId.trim().isEmpty ||
        view.sessionId.trim().isEmpty ||
        questions.isEmpty) {
      return false;
    }
    final Set<String> ids = <String>{};
    for (final HostAskQuestion question in questions) {
      final String id = question.id.trim();
      if (id.isEmpty ||
          question.question.trim().isEmpty ||
          !ids.add(id) ||
          (question.intentKind?.trim().isNotEmpty ?? false)) {
        return false;
      }
      final Set<String> labels = <String>{};
      for (final HostAskOption option in question.options) {
        final String label = option.label.trim();
        if (label.isEmpty || !labels.add(label)) return false;
      }
    }
    return true;
  }

  static void _onLifecycle(
    HostAskLifecycleEvent event,
    HostAskNotifier notifier,
  ) {
    if (event.kind == HostAskLifecycleKind.cancelled) {
      unawaited(notifier.cancel(event.eventId));
      AttentionInbox.instance.revoke('ask-${event.eventId}');
      AttentionInbox.instance.offerText(
        id: 'host-ask-synced-${event.eventId}',
        kind: AttentionKind.systemHealth,
        text: '电脑那边这条已经处理掉了，不用再答：${_summaryOf(event)}',
        urgent: false,
      );
      return;
    }
    if (event.kind == HostAskLifecycleKind.answered &&
        event.source == HostAskSource.local) {
      unawaited(notifier.cancel(event.eventId));
    }
  }

  static String _summaryOf(HostAskLifecycleEvent event) {
    for (final HostAskEntry entry
        in HostAskCoordination.instance.currentEntries) {
      if (entry.request.eventId == event.eventId) return entry.request.summary;
    }
    return event.reason ?? '这条提问';
  }

  static void _onNotificationTap(NotificationResponse response) {
    final String? payload = response.payload;
    if (payload != null && payload.startsWith('host-ask:')) {
      final List<String> parts = payload.split(':');
      if (parts.length >= 3 && parts[1].isNotEmpty) {
        AppRuntimeContainer.instance.rootNavigatorKey.currentState?.push(
          MaterialPageRoute<void>(
            builder: (BuildContext context) => const HostAskInboxPage(),
          ),
        );
        return;
      }
    }
    _previousTap?.call(response);
  }

  static void _bindNotificationTap(
    NotificationService service, {
    required NotificationTapCallback onTap,
  }) {
    service.onNotificationTap = onTap;
    _installedTap = onTap;
  }
}

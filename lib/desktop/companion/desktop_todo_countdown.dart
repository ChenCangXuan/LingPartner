import 'dart:async';
import 'dart:convert';

import '../../core/partner/todo_batch.dart';
import '../local_rpc.dart';
import 'desktop_todo_authority.dart';
import 'desktop_todo_intent.dart';
import 'desktop_todo_preferences.dart';

typedef DesktopTodoOffered = void Function(
  String? planId,
  String utteranceId,
  String messageId,
);

/// 一次可信发话只对应一份草稿。配对、原话、用户消息、回复消息和草稿
/// 都由电脑保存；新消息、失配、暂停或授权变化都会取消原计时。
final class DesktopTodoCountdown {
  DesktopTodoCountdown(
    this.preferences, {
    DateTime Function()? clock,
    Timer Function(Duration, void Function())? timerFactory,
  }) : _clock = clock ?? DateTime.now,
       _timerFactory = timerFactory ?? Timer.new;

  final DesktopTodoPreferencesStore preferences;
  final DateTime Function() _clock;
  final Timer Function(Duration, void Function()) _timerFactory;
  Timer? _due;
  Object _generation = Object();
  _Offer? _offer;
  (_Offer, DateTime)? _paused;

  void stop() {
    _generation = Object();
    _due?.cancel();
    _due = null;
    _offer = null;
    _paused = null;
  }

  /// 仅在已受理的纯文字发话之后调用。来源、配对和授权检查来自已认证入口，
  /// 不读取手机自报字段，也不因模型草稿反向建立资格。
  Future<DesktopTodoOffered?> accept(
    LocalRpcIdentity owner,
    DesktopTodoAdmission? admission,
    String text,
  ) async {
    stop();
    final generation = _generation;
    if (admission == null ||
        text.length > 300 ||
        (admission.paired &&
            (admission.pairing!.isEmpty || admission.guard == null))) {
      return null;
    }
    final source = admission;
    try {
      final settings = await preferences.read();
      if (!settings.accepts(source.origin)) return null;
      return (plan, utterance, message) {
        if (generation != _generation ||
            plan == null ||
            message.isEmpty ||
            utterance.isEmpty) {
          return;
        }
        final now = _clock().toUtc();
        _offer = _Offer(
          owner,
          plan,
          utterance,
          message,
          text,
          settings,
          now,
          source,
        );
      };
    } catch (_) {
      // A broken or unreadable opt-in must not prevent manual review.
      return null;
    }
  }

  void pause(String plan) {
    if (_offer?.id == plan || _paused?.$1.id == plan) stop();
  }

  // 只有原发起端暂停的合格批次，才保留一次在改稿后重新展示的资格。
  // 暂停绝不延续原截止时间，也不授予确认权限。
  void pauseForEdit(
    LocalRpcIdentity caller,
    String id,
    TodoBatch batch, {
    DesktopTodoAccess? access,
  }) {
    final prior = _offer;
    if (prior == null || prior.id != id) return;
    stop();
    final now = _clock().toUtc();
    if (prior.owns(caller, access) &&
        !now.isBefore(prior.created) &&
        (prior.deadline == null
            ? now.difference(prior.created) <= const Duration(minutes: 1)
            : now.isBefore(prior.deadline!)) &&
        _eligible(prior, batch, now)) {
      _paused = (prior, now);
    }
  }

  void revised(
    LocalRpcIdentity caller,
    String oldId,
    String newId,
    TodoBatch batch, {
    DesktopTodoAccess? access,
  }) {
    final pending = _paused;
    if (pending == null || pending.$1.id != oldId) {
      pause(oldId);
      return;
    }
    final (prior, since) = pending;
    stop();
    final now = _clock().toUtc();
    if (newId == oldId ||
        newId.isEmpty ||
        !prior.owns(caller, access) ||
        now.isBefore(since) ||
        now.difference(since) > const Duration(minutes: 5) ||
        !eligibleEditedTodos(batch, now)) {
      return;
    }
    _offer = _Offer(
      caller,
      newId,
      prior.utterance,
      prior.message,
      prior.text,
      prior.settings,
      now,
      prior.admission,
      edited: batch,
    );
  }

  bool _eligible(_Offer offer, TodoBatch batch, DateTime now) =>
      offer.edited != null
      ? jsonEncode(offer.edited!.items) == jsonEncode(batch.items) &&
            eligibleEditedTodos(batch, now)
      : matchesPersonalTodoRequest(
          offer.text,
          batch,
          created: offer.created,
          now: now,
        );

  RpcValues _view(int seconds, DateTime now, DateTime? deadline) => {
    'seconds': seconds,
    'now': now.millisecondsSinceEpoch,
    if (deadline != null) 'deadline': deadline.millisecondsSinceEpoch,
  };

  /// 只读核对不启动也不延长 deadline。手机入口只有在完整预告确实送达、
  /// 语音回读结束后，才由原配对发送 previewed。
  Future<RpcValues?> inspect(
    LocalRpcIdentity caller,
    String id,
    TodoBatch batch, {
    bool previewed = false,
    DesktopTodoAccess? access,
  }) async {
    final current = _offer;
    if (current == null || current.id != id) return null;
    if (access != null &&
        (access.messageId != current.message ||
            ((previewed || access.utteranceId != null) &&
                access.utteranceId != current.utterance))) {
      return null;
    }
    final pref = await preferences.read();
    if (!identical(_offer, current)) return null;
    final now = _clock().toUtc();
    final start = current.started;
    final expires = current.deadline;
    if (pref.version != current.settings.version ||
        pref.operation != current.settings.operation ||
        pref.seconds != current.settings.seconds ||
        pref.mode != current.settings.mode ||
        now.isBefore(start ?? current.created) ||
        (start == null &&
            now.difference(current.created) > const Duration(minutes: 1)) ||
        (expires != null &&
            now.difference(expires) > const Duration(seconds: 1)) ||
        !_eligible(current, batch, now)) {
      stop();
      return null;
    }
    if (!previewed) return _view(pref.seconds, now, expires);

    final pairing = current.admission.pairing;
    final ownsOffer = identical(current.owner, caller);
    final local = pairing == null && access == null && ownsOffer;
    final paired =
        pairing != null &&
        access != null &&
        access.pairing == pairing &&
        ownsOffer;
    if (!local && !paired) return null;
    if (pairing != null) {
      final guard = current.admission.guard!;
      try {
        await guard();
      } catch (_) {
        stop();
        rethrow;
      }
      if (!identical(_offer, current)) return null;
    }
    final startedAt = _clock().toUtc();
    if (current.started == null) {
      current.started = startedAt;
      current.deadline = startedAt.add(Duration(seconds: pref.seconds));
    }
    return _view(pref.seconds, startedAt, current.deadline);
  }

  /// 到期动作由电脑的时钟和唯一领取事务决定。手机只可能触发核对，
  /// 不能提交任意确认，也不能把 deadline 前的时间说成已到期。
  Future<void> requireDue(
    LocalRpcIdentity caller,
    String id,
    TodoBatch batch,
  ) async {
    final current = _offer;
    if (current == null ||
        current.id != id ||
        !identical(current.owner, caller)) {
      throw LocalRpcError.conflict;
    }
    final guard = current.admission.guard;
    if (guard != null) {
      try {
        await guard();
      } catch (_) {
        stop();
        throw LocalRpcError.conflict;
      }
      if (!identical(_offer, current)) throw LocalRpcError.conflict;
    }
    final state = await inspect(caller, id, batch);
    final deadline = state?['deadline'];
    if (state == null || deadline is! int || (state['now'] as int) < deadline) {
      throw LocalRpcError.conflict;
    }
    pause(id);
  }

  /// 电脑进程内的到期触发器。回调仍需经过 requireDue 和唯一领取，
  /// 所以重复回调、迟到请求或确认竞态都不会写出第二批。
  void scheduleDue(DateTime deadline, Future<void> Function() action) {
    final offer = _offer;
    if (offer == null ||
        offer.deadline?.millisecondsSinceEpoch !=
            deadline.millisecondsSinceEpoch) {
      return;
    }
    final generation = _generation;
    _due?.cancel();
    void arm() {
      if (generation != _generation || !identical(_offer, offer)) return;
      final wait = deadline.difference(_clock().toUtc());
      _due = _timerFactory(wait.isNegative ? Duration.zero : wait, () {
        if (generation != _generation || !identical(_offer, offer)) return;
        if (_clock().toUtc().isBefore(deadline)) {
          arm();
          return;
        }
        _due = null;
        unawaited(() async {
          try {
            await action();
          } catch (_) {
            // A missed or revoked deadline must leave the draft untouched.
          }
        }());
      });
    }

    arm();
  }
}

final class _Offer {
  _Offer(
    this.owner,
    this.id,
    this.utterance,
    this.message,
    this.text,
    this.settings,
    this.created,
    this.admission, {
    this.edited,
  });

  final TodoBatch? edited;

  bool owns(LocalRpcIdentity caller, DesktopTodoAccess? access) =>
      identical(caller, owner) &&
      (access == null
          ? admission.pairing == null
          : admission.pairing == access.pairing && access.messageId == message);

  final LocalRpcIdentity owner;
  final String id, utterance, message, text;
  final DesktopTodoPreferences settings;
  final DateTime created;
  final DesktopTodoAdmission admission;
  DateTime? started, deadline;
}

/// 对话页的草稿暂存与会话切换（从控制器的 part 整理回业务模块）。
///
/// ## 为什么要独立成一个模块
///
/// 输入框是整页共用的一只控制器，切会话时若不搬运，半截文字会跟着走到新会话，
/// 既可能被误发到别的会话，也会覆盖目标会话自己没发完的内容。这里只做进程内
/// 暂存：键是 (personaKey, sessionId)，值是该会话未发送的正文、光标与暂存附件。
/// 不做跨重启持久化，也不引入新的存储系统。
///
/// 本文件不 import 控制器（控制器 import 本文件），需要的页面能力一律以闭包传入，
/// 与 `lib/ui/partner_write_flow.dart` 同一路数，避免两个库互相 import。
library;

import 'package:flutter/foundation.dart' show ValueNotifier, debugPrint;
import 'package:flutter/widgets.dart' show TextEditingController, TextSelection;

import '../router/session_registry.dart' show PartnerArchivedSessionVersion;
import '../services/file_library/chat_attachment_service.dart'
    show ChatStagedAttachment;

typedef PartnerDraftSnapshot = ({
  String text,
  TextSelection selection,
  List<ChatStagedAttachment> attachments,
});

/// 一次会话切换需要的页面能力；控制器在构造时把它们挂上来。
typedef PartnerSwitchHooks = ({
  int Function() viewEpoch,
  String Function() personaKey,
  String Function() sessionId,
  bool Function() attached,
  void Function(String sessionId) stopReadAloud,
  Future<void> Function() releaseRunner,
  void Function() beginSwitch,
  void Function(String sessionId) setSessionId,
  void Function() resetUi,
  Future<void> Function() wire,
});

/// 按「伙伴 + 会话」隔离的未发送内容。
class PartnerDraftStash {
  PartnerDraftStash({
    required this.field,
    required this.staged,
    required this.onObservedText,
    required this.hooks,
  });

  final TextEditingController? field;
  final ValueNotifier<List<ChatStagedAttachment>> staged;
  final void Function(String text) onObservedText;
  final PartnerSwitchHooks hooks;
  final Map<String, PartnerDraftSnapshot> _entries =
      <String, PartnerDraftSnapshot>{};

  /// 键用不可见分隔符拼接，避免伙伴名与会话 id 拼出撞键。
  static String keyOf(String personaKey, String sessionId) =>
      '$personaKey\u0000$sessionId';

  int get length => _entries.length;

  /// 把当前输入框的内容记到 [personaKey]/[sessionId] 名下；空内容直接抹掉。
  void stashFor(String personaKey, String sessionId) {
    final String key = keyOf(personaKey, sessionId);
    final TextEditingController? input = field;
    if (input == null) return;
    final String text = input.text;
    final List<ChatStagedAttachment> attachments =
        List<ChatStagedAttachment>.of(staged.value);
    if (text.isEmpty && attachments.isEmpty) {
      _entries.remove(key);
      return;
    }
    _entries[key] = (
      text: text,
      selection: input.selection,
      attachments: attachments,
    );
  }

  /// 换成 [personaKey]/[sessionId] 自己的草稿；没有就清空，绝不留下上一份。
  void restoreFor(String personaKey, String sessionId) {
    final PartnerDraftSnapshot? snapshot =
        _entries[keyOf(personaKey, sessionId)];
    final TextEditingController? input = field;
    if (snapshot == null) {
      input?.clear();
      staged.value = const <ChatStagedAttachment>[];
      onObservedText('');
      return;
    }
    if (input != null) {
      input.text = snapshot.text;
      final int limit = snapshot.text.length;
      final TextSelection selection = snapshot.selection;
      input.selection = selection.isValid && selection.end <= limit
          ? selection
          : TextSelection.collapsed(offset: limit);
    }
    staged.value =
        List<ChatStagedAttachment>.unmodifiable(snapshot.attachments);
    onObservedText(snapshot.text);
  }

  /// 这条草稿已经发出去了，丢掉暂存条目。
  ///
  /// 发送会清空输入框，但暂存里还留着发之前那份；不清掉的话，切走再切回来
  /// 会把已经发过的文字重新填回输入框，看起来像「刚才那句没发出去」。
  void forgetFor(String personaKey, String sessionId) =>
      _entries.remove(keyOf(personaKey, sessionId));

  /// 发送失败把原话还回输入框；框里已有新内容时不动它。
  void restoreFailed(String? sent) {
    final TextEditingController? input = field;
    if (sent == null || sent.isEmpty || input == null) return;
    if (input.text.isNotEmpty) return;
    input.text = sent;
    input.selection = TextSelection.collapsed(offset: sent.length);
  }

  /// 切到 [nextId]：先存旧稿、再切身份、回填目标稿，最后按三重身份重连。
  Future<void> switchTo(String nextId) async {
    final int applying = hooks.viewEpoch();
    final String owner = hooks.personaKey();
    final String leaving = hooks.sessionId();
    stashFor(owner, leaving);
    hooks.stopReadAloud(leaving);
    final Future<void> released = hooks.releaseRunner();
    hooks.beginSwitch();
    hooks.setSessionId(nextId);
    hooks.resetUi();
    restoreFor(owner, nextId);
    try {
      await released;
    } on Object catch (error) {
      debugPrint('历史会话释放旧运行器失败 type=${error.runtimeType}');
    }
    if (hooks.attached() &&
        hooks.viewEpoch() == applying &&
        hooks.personaKey() == owner &&
        hooks.sessionId() == nextId) {
      await hooks.wire();
    }
  }
}

/// 删除已归档会话：只有真删掉才丢掉它名下的草稿。
///
/// 删除失败时用户可能还要回到那行重试，草稿先留着；成功才清理，
/// 避免进程内留下指向已不存在会话的死条目。
Future<bool> deleteArchivedWithDraftCleanup(
  PartnerDraftStash stash, {
  required String Function() personaKey,
  required String targetId,
  required PartnerArchivedSessionVersion expected,
  required Future<bool> Function({
    required String personaKey,
    required String targetId,
    required PartnerArchivedSessionVersion expected,
  })
  delete,
}) async {
  // 伙伴身份必须在 await 之前取：删除要等数据库，期间用户可能换了伙伴，
  // 事后按当时身份取会清到别人名下的草稿，真删掉的那条反而留着。
  final String owner = personaKey();
  final bool deleted = await delete(
    personaKey: owner,
    targetId: targetId,
    expected: expected,
  );
  if (deleted) stash.forgetFor(owner, targetId);
  return deleted;
}

/// 页面还在、但「正在看的」是否仍是这一轮所属的会话与伙伴。
///
/// 卡片加载要 await，期间用户可能已经切走；只查 attached 会把旧会话的
/// 回复、卡片、失败回填统统画进新会话。
bool isStillOnOwner(
  bool attached,
  String session,
  String persona,
  String ownerSession,
  String ownerPersona,
) =>
    attached && session == ownerSession && persona == ownerPersona;

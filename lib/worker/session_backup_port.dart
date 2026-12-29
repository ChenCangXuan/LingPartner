/// 伙伴对话的备份端口：`hasFullCopy` 的唯一真源是伙伴域 `session_history` 表。
///
/// ## 真源与判据（契约 `04` §4.7.9）
///
/// `SegmentDigest` 用 `hasFullCopy(startSeq, endSeq)` 判断某段原文是否还有完整
/// 副本：只有查得到副本才允许折叠，查不到就折等于把唯一的原文撕掉。
///
/// 伙伴主对话与自建会话的条目（`SessionEntry`）逐条落伙伴域的 `session_history`
/// 表（`origin = 'partner'`，主键 `(sessionId, seq)`）。因此这个问题有确定答案：
/// **该会话该区间内每一条 `seq` 都在表里才回 `true`，缺一条即 `false`**。
///
/// 因此本文件有两个实现：
///
/// | 实现 | 什么时候能出现 |
/// |---|---|
/// | [SessionHistoryBackupPort] | 生产装配**必须**用它（数据层起来了就有表） |
/// | [UnavailableSessionBackupPort] | **只允许**「表还没初始化」（数据层没起来、
///   建表失败）这一种情形，且必须在诊断面显示为装配失败 |
///
/// **静默降级成「永远不折」是缺陷，不是保守。** 它让四道否决里的第三道恒为否，
/// 保留窗口与折叠在生产链路上整体退化成纸面条款——功能看起来装了，实际一次
/// 也不会生效，而且没有任何报错指向这里。
library;

import 'package:drift/drift.dart';

import '../data/db/databases.dart';
import '../data/db/tables.dart';
import '../router/segment_digest.dart';

/// 基于 `session_history` 的备份端口（生产实现）。
///
/// ## 快照语义（为什么这是安全的）
///
/// [load] 在构造期把该会话 `origin = 'partner'` 的全部 `seq` 装进内存 `Set`，
/// [hasFullCopy] 只在这个快照上做区间判定——它是同步方法（`BackupPort` 的签名
/// 如此），不能在调用点查库。
///
/// 由此得到的偏差只有一个方向：**装载之后、[refresh] 之前新写入的 `seq` 不在
/// 快照里，于是会被判成「没有副本」而返回 `false`**。这个偏差是保守的：
/// 旧快照只会让本该放行的折叠多等一轮，**不会把没有副本的区间误报成已备份**。
/// 反过来（装载时放行、之后删行）才危险，而本表只按保留期滚动删除；保留期是
/// 30 天，远长于单次折叠的时间尺度。
///
/// [refresh] 是写入侧的重新装载入口：伙伴会话跑完一轮、条目落库之后调用。
/// 现在的调用链是生产链路而不是占位——`lib/router/session_window_session.dart`
/// 把它转成 `afterEntriesPersisted` 回调交给 `PartnerConversationRunner`，
/// 由 `lib/main.dart` 与 `lib/ui/partner_conversation_page.dart` 在每轮落库后
/// 触发。不刷新的后果就是上面说的那个保守偏差：本该放行的折叠多等一轮。
class SessionHistoryBackupPort implements BackupPort {
  SessionHistoryBackupPort._(this._db, this._sessionId, this._seqs);

  final PartnerDatabase _db;
  final String _sessionId;
  Set<int> _seqs;

  /// 装载一个伙伴会话已落库的 `seq` 快照。
  ///
  /// 只取 `origin = 'partner'` 且 `sessionId` 等于 [sessionId] 的行：远程宿主
  /// 事件（`origin = 'remote'`）**不构成伙伴对话的备份**，它们连同一段对话都
  /// 不是（契约 `04` §4.7.9）。
  static Future<SessionHistoryBackupPort> load(
    PartnerDatabase db, {
    required String sessionId,
  }) async {
    final Set<int> seqs = await _loadSeqs(db, sessionId);
    return SessionHistoryBackupPort._(db, sessionId, seqs);
  }

  /// 重新装载快照（写侧落库后调用）。本波尚未接线。
  Future<void> refresh() async {
    _seqs = await _loadSeqs(_db, _sessionId);
  }

  @override
  bool hasFullCopy(int startSeq, int endSeq) {
    // 空区间或倒序区间没有「完整副本」可言；折叠的区间合法性另有校验，
    // 这里只保证本方法不会因为一个退化区间回 true。
    if (startSeq >= endSeq) return false;
    final Set<int> snapshot = _seqs;
    // 区间长度大于快照容量时必然缺条，先挡掉，避免超大区间把循环拖成死循环。
    if ((endSeq - startSeq + 1) > snapshot.length) return false;
    for (int seq = startSeq; seq <= endSeq; seq++) {
      if (!snapshot.contains(seq)) return false;
    }
    return true;
  }

  static Future<Set<int>> _loadSeqs(PartnerDatabase db, String sessionId) async {
    final List<TypedResult> rows = await (db.selectOnly(db.sessionHistory)
          ..addColumns(<Expression<Object>>[db.sessionHistory.seq])
          ..where(db.sessionHistory.sessionId.equals(sessionId) &
              db.sessionHistory.origin.equals(SessionHistoryOrigin.partner)))
        .get();
    return <int>{
      for (final TypedResult row in rows) row.read(db.sessionHistory.seq)!,
    };
  }
}

/// 「表还没初始化」时的占位端口：恒返回 `false`。
///
/// 这是**唯一**允许出现它的情形：数据层没起来、建表失败，此时确实无从查证
/// 副本，只能 fail-closed。生产装配必须换成 [SessionHistoryBackupPort]；
/// 把它当默认值长期注入是缺陷（见库级说明）。
class UnavailableSessionBackupPort implements BackupPort {
  const UnavailableSessionBackupPort();

  @override
  bool hasFullCopy(int startSeq, int endSeq) => false;
}
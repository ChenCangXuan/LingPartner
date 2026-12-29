/// 人格面板的数据面（契约 `03` §3.7.1–§3.7.3；验收 G13、G14）。
///
/// ## 三条通道（§3.7 的骨架）
///
/// | 通道 | 契约 | 验收 |
/// |---|---|---|
/// | **可读** | §3.7.1：L1 全部分段可读，每段显示 `status`/`revision`/`updated_at`/正文/`evidence_refs` | G13 |
/// | **可回滚** | §3.7.2：任一历史 revision 可恢复为当前，**实现为追加一条新 revision**（`supersedes` 指向被恢复的旧版），不截断版本链 | G13 附带 |
/// | **可编辑** | §3.7.3：用户可直接改 L1 正文，但**走修订提案，不是直接覆盖** | G14 |
///
/// ## G13 的硬要求（§3.7.1 原文）
///
/// > 每条引用可点回其原始 L3 记录（episode / 印象 / 信念 / 记忆），
/// > 并能看到该记录的 revision。
/// > **做不到「点回证据」的可见不算可见**——只有正文的展示等于让用户
/// > 对着无法核验的自我陈述。
///
/// 这句话把「可见」的门槛抬到了「可核验」。所以本文件里
/// [NarrativeSection.evidenceRefs] 的每一项都**必须**带
/// `kind` + `id` + `revision` 三件——缺 revision 的引用不满足「点回并能看到 revision」。
///
/// 另有两条呈现纪律：
/// - `stale` 段**以可见标记呈现而非隐藏**（用户有权知道伙伴对自己哪部分没把握）；
/// - `retracted` 段**进入历史列表而非消失**（规则六）。
///
/// ## G14 的三条纪律（§3.7.3 原文）
///
/// 1. **人工编辑必须带读取时基线**（`baseline_revision`）；
/// 2. **基线过期返回稳定冲突**（同一场景同一错误码，界面可复现），**不静默覆盖**；
/// 3. **人工修订后，同源巩固只能追加证据引用或置信度修订，不能改写人工设定的正文/取值**；
///    新证据若要求改变它，必须另起一条**用户确认的修订提案**。
library;

/// L1 分段的 `status` 闭集。
///
/// **`stale` 不是「不可用」**：它表示「与 L2 脱节」，正文仍然有效，
/// 只是需要用户知道「伙伴对自己这部分没把握」（§3.7.1 额外展示）。
enum NarrativeStatus {
  /// 候选（巩固管线产出，尚未激活）。
  candidate('candidate'),

  /// 当前有效。
  active('active'),

  /// 与 L2 脱节（**必须可见标记，不隐藏**）。
  stale('stale'),

  /// 已撤回（**进入历史列表而非消失**）。
  retracted('retracted');

  const NarrativeStatus(this.wire);

  final String wire;

  static NarrativeStatus? tryParse(String? value) {
    for (final NarrativeStatus s in values) {
      if (s.wire == value) return s;
    }
    return null;
  }

  /// 是否参与当前投影。
  bool get participatesInProjection => this == active;

  /// 是否必须在界面上带可见标记（§3.7.1）。
  bool get needsVisibleMark => this == stale || this == retracted;

  static const List<String> allWires = <String>[
    'candidate',
    'active',
    'stale',
    'retracted',
  ];
}

/// 证据引用（§3.7.1「点回原始 L3 记录并能看到该记录的 revision」）。
///
/// **三件都必须有**：`kind`（哪一类 L3）、`id`（哪个对象）、`revision`（哪一版）。
/// 缺 revision 的引用无法「看到该记录的 revision」，因此不算可核验。
class EvidenceRef {
  const EvidenceRef({
    required this.kind,
    required this.id,
    required this.revision,
  });

  /// L3 类别：`episode` / `impression` / `belief` / `memory`。
  final String kind;

  /// 对象 id。
  final String id;

  /// 该记录的 revision（**必填**：没有它就无法「看到 revision」）。
  final int revision;

  /// 四类 L3（§3.7.1 括注）。
  static const List<String> l3Kinds = <String>[
    'episode',
    'impression',
    'belief',
    'memory',
  ];

  /// 是否可核验（三件齐全且 kind 在闭集内）。
  bool get isVerifiable =>
      kind.isNotEmpty && id.isNotEmpty && revision > 0 && l3Kinds.contains(kind);

  /// 深链（`kind://id#rev`），供界面「点回」用。
  String get deepLink => '$kind://$id#rev$revision';

  Map<String, Object?> toJson() => <String, Object?>{
    'kind': kind,
    'id': id,
    'revision': revision,
  };

  static EvidenceRef? tryParse(Object? json) {
    if (json is! Map) return null;
    final Object? kind = json['kind'];
    final Object? id = json['id'];
    final Object? rev = json['revision'];
    if (kind is! String || id is! String || rev is! int) return null;
    return EvidenceRef(kind: kind, id: id, revision: rev);
  }
}

/// 一个 L1 分段（§3.7.1 要求显示的六件）。
class NarrativeSection {
  const NarrativeSection({
    required this.personaKey,
    required this.sectionKey,
    required this.status,
    required this.revision,
    required this.updatedAt,
    required this.body,
    required this.evidenceRefs,
    this.confidenceMilli = 500,
    this.wasUserEdited = false,
  });

  final String personaKey;

  /// 分段键（`(persona_key, section_key)` 是唯一性判据，§3.3.1）。
  final String sectionKey;

  final NarrativeStatus status;

  /// 版本号（**只增不减**，§3.7.2）。
  final int revision;

  final DateTime updatedAt;

  /// 正文。
  final String body;

  /// 证据引用（**每条都必须可核验**）。
  final List<EvidenceRef> evidenceRefs;

  /// 置信度（毫表示）。
  final int confidenceMilli;

  /// 是否是人工设定的正文（§3.7.3 第 3 条：巩固不得改写它）。
  final bool wasUserEdited;

  /// 是否可参与当前投影。
  bool get participatesInProjection => status.participatesInProjection;

  /// 是否必须在界面带可见标记。
  bool get needsVisibleMark => status.needsVisibleMark;

  /// 是否满足 G13 的「可核验」门槛。
  ///
  /// **人工修订段允许 `evidence_refs` 为空**（§3.7.3 末条：「人的裁定优先于
  /// 证据要求」），但**仅限人工段**——巩固产出的段必须有可核验引用。
  bool get satisfiesVerifiability {
    if (wasUserEdited) return true;
    return evidenceRefs.isNotEmpty && evidenceRefs.every(
      (EvidenceRef r) => r.isVerifiable,
    );
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'personaKey': personaKey,
    'sectionKey': sectionKey,
    'status': status.wire,
    'revision': revision,
    'updatedAt': updatedAt.toIso8601String(),
    'body': body,
    'evidenceRefs': <Object?>[
      for (final EvidenceRef r in evidenceRefs) r.toJson(),
    ],
    'confidenceMilli': confidenceMilli,
    'wasUserEdited': wasUserEdited,
  };
}

/// 修订提案的结局码（§3.7.3 第 2 条：**稳定冲突**）。
///
/// 「稳定」的含义是：同一冲突场景永远返回同一个码，界面可复现。
/// 所以它是**闭集枚举**，不是自由字符串。
enum ProposalOutcome {
  /// 接受（进入待确认状态）。
  accepted('accepted'),

  /// **基线过期**：用户读到的是旧版本，期间已被改过。
  ///
  /// 这是 §3.7.3 第 2 条那个「稳定冲突」的唯一码。
  baselineStale('memory-baseline-stale'),

  /// 正文为空。
  emptyBody('proposal-empty-body'),

  /// 基线版本号非法（<= 0）。
  invalidBaseline('proposal-invalid-baseline'),

  /// 该段已被撤回（不能对已撤回段提修订）。
  sectionRetracted('proposal-section-retracted');

  const ProposalOutcome(this.code);

  final String code;

  /// 是否为冲突（需要用户重新查看/确认）。
  bool get isConflict =>
      this == baselineStale ||
      this == invalidBaseline ||
      this == sectionRetracted;

  static const List<String> allCodes = <String>[
    'accepted',
    'memory-baseline-stale',
    'proposal-empty-body',
    'proposal-invalid-baseline',
    'proposal-section-retracted',
  ];
}

/// 一次修订提案（§3.7.3）。
///
/// **它不直接覆盖**：提案是「我想把这一段改成这样」，
/// 带着用户读取时的基线版本；接受后进待确认，确认后才追加新 revision。
class RevisionProposal {
  const RevisionProposal({
    required this.proposalId,
    required this.personaKey,
    required this.sectionKey,
    required this.baselineRevision,
    required this.proposedBody,
    required this.createdAt,
  });

  final String proposalId;
  final String personaKey;
  final String sectionKey;

  /// 用户读取时看到的版本号（**必填**，§3.7.3 第 1 条）。
  final int baselineRevision;

  /// 用户改后的正文。
  final String proposedBody;

  final DateTime createdAt;

  /// 是否带合法基线。
  bool get hasValidBaseline => baselineRevision > 0;

  Map<String, Object?> toJson() => <String, Object?>{
    'proposalId': proposalId,
    'personaKey': personaKey,
    'sectionKey': sectionKey,
    'baselineRevision': baselineRevision,
    'proposedBody': proposedBody,
    'createdAt': createdAt.toIso8601String(),
  };
}

/// 一次提案的裁决。
class ProposalVerdict {
  const ProposalVerdict({
    required this.outcome,
    this.currentRevision,
    this.detail,
  });

  final ProposalOutcome outcome;

  /// 当前实际版本（冲突时给出，供界面提示「你读到的是 N，现在是 M」）。
  final int? currentRevision;

  final String? detail;

  bool get accepted => outcome == ProposalOutcome.accepted;

  /// 稳定的冲突说明（**同一场景同一文案**）。
  String get conflictMessage {
    switch (outcome) {
      case ProposalOutcome.baselineStale:
        return '这段在你阅读之后已被更新（你读到的是第 '
            '${currentRevision == null ? '?' : currentRevision! - 1} 版，'
            '现在是第 $currentRevision 版）。请重新查看后再改。';
      case ProposalOutcome.emptyBody:
        return '正文不能为空。';
      case ProposalOutcome.invalidBaseline:
        return '缺少读取时的基线版本，无法安全地提交修订。';
      case ProposalOutcome.sectionRetracted:
        return '这段已撤回，不能再提修订。';
      case ProposalOutcome.accepted:
        return '';
    }
  }
}

/// 人格面板的数据面（§3.7）。
///
/// **它只做判定，不写库**：真正的写入走 `MemoryStore`（唯一写入口，M1）。
/// 这个分工的理由是「可读/可回滚/可编辑」三条通道的**判据**要能穷举测试，
/// 而写库要碰文件系统。
abstract final class PersonaPanel {
  /// 判定一次修订提案（§3.7.3 的三条纪律）。
  ///
  /// 顺序不可换：
  /// 1. 段已撤回 → 拒绝（对已撤回段提修订是无意义的）；
  /// 2. 基线非法 → 拒绝；
  /// 3. 正文为空 → 拒绝；
  /// 4. **基线过期** → 稳定冲突（**不静默覆盖**）。
  static ProposalVerdict judgeProposal({
    required RevisionProposal proposal,
    required NarrativeSection current,
  }) {
    if (current.status == NarrativeStatus.retracted) {
      return const ProposalVerdict(
        outcome: ProposalOutcome.sectionRetracted,
      );
    }
    if (!proposal.hasValidBaseline) {
      return const ProposalVerdict(
        outcome: ProposalOutcome.invalidBaseline,
      );
    }
    if (proposal.proposedBody.trim().isEmpty) {
      return const ProposalVerdict(outcome: ProposalOutcome.emptyBody);
    }
    if (proposal.baselineRevision != current.revision) {
      // **稳定冲突**：同一场景同一码，界面可复现。
      return ProposalVerdict(
        outcome: ProposalOutcome.baselineStale,
        currentRevision: current.revision,
      );
    }
    return ProposalVerdict(
      outcome: ProposalOutcome.accepted,
      currentRevision: current.revision,
    );
  }

  /// 接受提案后产生的**新分段**（追加 revision，不覆盖）。
  ///
  /// 三件事一起发生：
  /// 1. `revision` 加一（**只增不减**）；
  /// 2. `wasUserEdited = true`（此后巩固不得改写正文，§3.7.3 第 3 条）；
  /// 3. `status = active`（人工裁定直接生效，人的裁定优先于证据要求）。
  static NarrativeSection acceptProposal({
    required RevisionProposal proposal,
    required NarrativeSection current,
    required DateTime at,
  }) => NarrativeSection(
    personaKey: current.personaKey,
    sectionKey: current.sectionKey,
    status: NarrativeStatus.active,
    revision: current.revision + 1,
    updatedAt: at,
    body: proposal.proposedBody,
    // **人工段保留原有引用**（不因改正文而丢掉证据链）。
    evidenceRefs: current.evidenceRefs,
    confidenceMilli: current.confidenceMilli,
    wasUserEdited: true,
  );

  /// 回滚到某个历史 revision（§3.7.2）。
  ///
  /// **实现为追加一条新 revision**，`supersedes` 指向被恢复的旧版内容；
  /// **不截断版本链、不改写历史**。
  static NarrativeSection revertTo({
    required NarrativeSection current,
    required NarrativeSection historical,
    required DateTime at,
  }) => NarrativeSection(
    personaKey: current.personaKey,
    sectionKey: current.sectionKey,
    status: NarrativeStatus.active,
    // **新版本号 = 当前 + 1**（不是「回到旧版本号」）——
    // 那会截断版本链，而 §3.7.2 明令不许。
    revision: current.revision + 1,
    updatedAt: at,
    body: historical.body,
    evidenceRefs: historical.evidenceRefs,
    confidenceMilli: historical.confidenceMilli,
    wasUserEdited: historical.wasUserEdited,
  );

  /// 巩固写入前的检查（§3.7.3 末条禁令）。
  ///
  /// > 不许巩固与人工编辑在同一事务里竞态覆盖：
  /// > 巩固写 L1 前必须检查 `baseline_revision`；不一致则本次巩固该段作废
  /// > 并记录，等下一轮。
  ///
  /// 返回 true 表示**可以写**；false 表示本次作废。
  static bool consolidationMayWrite({
    required NarrativeSection current,
    required int consolidationBaselineRevision,
  }) {
    // 人工段：巩固**只能追加证据引用或置信度**，不能改写正文。
    // 本判据只管「能不能写这一段的正文」——所以人工段一律 false。
    if (current.wasUserEdited) return false;
    return consolidationBaselineRevision == current.revision;
  }

  /// 把一组分段整理成界面要显示的形态（§3.7.1）。
  ///
  /// 三条纪律：
  /// 1. `active` 与 `stale` 都进当前列表（**stale 不隐藏**）；
  /// 2. `retracted` 进历史列表（**不消失**）；
  /// 3. `candidate` 不进用户可见列表（它还没被激活）。
  static PersonaPanelView project(List<NarrativeSection> sections) {
    final List<NarrativeSection> current = <NarrativeSection>[];
    final List<NarrativeSection> history = <NarrativeSection>[];
    for (final NarrativeSection s in sections) {
      if (s.status == NarrativeStatus.retracted) {
        history.add(s);
      } else if (s.status == NarrativeStatus.active ||
          s.status == NarrativeStatus.stale) {
        current.add(s);
      }
      // candidate 两边都不进。
    }
    current.sort(
      (NarrativeSection a, NarrativeSection b) =>
          a.sectionKey.compareTo(b.sectionKey),
    );
    history.sort(
      (NarrativeSection a, NarrativeSection b) =>
          b.revision.compareTo(a.revision),
    );
    return PersonaPanelView(current: current, history: history);
  }
}

/// 人格面板的显示形态（§3.7.1）。
class PersonaPanelView {
  const PersonaPanelView({required this.current, required this.history});

  /// 当前分段（含 `stale`，**带可见标记**）。
  final List<NarrativeSection> current;

  /// 历史分段（含 `retracted`，**不消失**）。
  final List<NarrativeSection> history;

  /// 当前分段里有多少带可见标记（供界面提示「有 N 处伙伴没把握」）。
  int get markedCount =>
      current.where((NarrativeSection s) => s.needsVisibleMark).length;

  /// 是否有不可核验的段（G13 的「做不到点回证据的可见不算可见」）。
  bool get hasUnverifiableSections => current.any(
    (NarrativeSection s) => !s.satisfiesVerifiability,
  );

  /// 不可核验的分段键（逐项列出，便于诊断）。
  List<String> get unverifiableSectionKeys => <String>[
    for (final NarrativeSection s in current)
      if (!s.satisfiesVerifiability) s.sectionKey,
  ];
}

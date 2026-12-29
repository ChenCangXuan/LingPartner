/// 伙伴域心智目录白名单与路径 jail（契约 `04` §4.2.1、§4.3.5；`05` §5.3.4）。
///
/// 这是 M7（目录白名单封闭）与 M5（路径 jail）的唯一实现，也是所有心智写入的
/// 第一道闸。**它必须在任何文件 IO 之前执行**：白名单是白名单式判定，
/// 不做「先求值再检查是否越界」——后者在符号链接与编码变体下会漏。
///
/// 四条判据（§4.3.5 的顺序，不可调换）：
/// 1. 字符串规范化：空串 / NUL / 绝对路径 / 任意 `..` 段 / 任意大小写 `.git` 段
///    一律拒；反斜杠统一为 `/`；空段与 `.` 段丢弃。
/// 2. realpath 越界检查：对目标最近存在的祖先求 realpath，与 realpath(记忆根)
///    求相对，结果以 `..` 开头或是绝对路径即拒。
/// 3. 目录白名单：目标必须落在 §4.2.1 列出的路径内；`journal/revisions/` 之外
///    不许两级嵌套。落在目录里的对象，最终段文件名还必须匹配
///    `^[A-Za-z0-9_-]+\.md$`（契约 `09` §9.2.4）——段结构挡不住
///    含空格、含第二个点的畸形名。
/// 4. personaKey 白名单：第一段必须是当前 pack 里的 persona key。
///
/// `..` 无条件拒绝，不做「允许后检查是否越界」。
library;

import 'dart:io';

import 'package:path/path.dart' as p;

import 'memory_types.dart';

/// 心智对象的目录类别（§4.2.1 的目录树）。
enum MemoryArea {
  /// L0 渲染产物（SOUL.md）。
  soul('SOUL.md', isDirectory: false, isFile: true),

  /// 常驻索引（MEMORY.md）。
  memoryIndex('MEMORY.md', isDirectory: false, isFile: true),

  /// L2 当前快照（self_state.md）。
  selfState('self_state.md', isDirectory: false, isFile: true),

  /// L1 有界分段。
  selfNarrative('self_narrative', isDirectory: true, isFile: false),

  /// L3 经历。
  episodes('episodes', isDirectory: true, isFile: false),

  /// L3 印象-关系。
  impressions('impressions', isDirectory: true, isFile: false),

  /// L3 信念。
  beliefs('beliefs', isDirectory: true, isFile: false),

  /// L3 工作上下文。
  workContext('work_context', isDirectory: true, isFile: false),

  /// L3 环境事实。
  environmentFacts('environment_facts', isDirectory: true, isFile: false),

  /// L3 行动经验。
  actionExperience('action_experience', isDirectory: true, isFile: false),

  /// L4 用户画像快照（契约 `05` §5.3.1）：`portrait/<YYYY-MM-DD>.md`。
  ///
  /// 目录型：jail 的「目录型恰好两段」规则天然允许 `portrait/<日期>.md`
  /// 这一级嵌套，故**不需要**新增 allowsNesting——多开一个嵌套白名单
  /// 就等于给 `portrait/任意/更深` 开门（§4.3.5 第 3 条只放行 journal）。
  ///
  /// 它不是 L3 证据：`ConsolidationEvidenceSource.evidenceAreas` 显式排除它，
  /// 否则 L4 快照会被当成巩固输入，画像就会喂回给自己（§5.4.1 禁止）。
  portrait('portrait', isDirectory: true, isFile: false),

  /// 写入事件流水与 revision 快照的父目录。
  journal('journal', isDirectory: true, isFile: false, allowsNesting: true);

  const MemoryArea(
    this.segment, {
    required this.isDirectory,
    required this.isFile,
    this.allowsNesting = false,
  });

  /// 在 persona 目录里的那一级名字。
  final String segment;

  /// 是否是一个目录（而不是顶层单个文件）。
  final bool isDirectory;

  /// 是否是一个顶层单个文件。
  final bool isFile;

  /// 是否允许两级嵌套（只有 journal 允许：`journal/revisions/<objectId>/<rev>.md`）。
  final bool allowsNesting;

  /// 类型 → 目录段（L1/L2/索引/锚点也在内，只回答「落在哪」）。
  ///
  /// 单一实现：可搜索子集（`MemoryPortImpl._areaOf`）与裸对象 ID 反解
  /// （D40）都从这里取，避免两处各写一份 switch 后慢慢漂移（I5）。
  static MemoryArea? areaOfType(MemoryType type) => switch (type) {
    MemoryType.workContext => MemoryArea.workContext,
    MemoryType.environmentFact => MemoryArea.environmentFacts,
    MemoryType.episode => MemoryArea.episodes,
    MemoryType.impressionRelation => MemoryArea.impressions,
    MemoryType.belief => MemoryArea.beliefs,
    MemoryType.actionExperience => MemoryArea.actionExperience,
    MemoryType.selfNarrative => MemoryArea.selfNarrative,
    MemoryType.selfState => MemoryArea.selfState,
    MemoryType.memoryIndex => MemoryArea.memoryIndex,
    MemoryType.portrait => MemoryArea.portrait,
    MemoryType.anchor => MemoryArea.soul,
  };

  static MemoryArea? bySegment(String segment) {
    for (final MemoryArea area in values) {
      if (area.segment == segment) return area;
    }
    return null;
  }
}

/// 伙伴域设置文件名（persona 根下的顶层单文件）。
///
/// **它不是心智对象**：没有 front-matter、没有 revision 链、不进召回、不进
/// bundle 的 L3 段。但契约 `12` §12.4.1 把它的物理位置定在
/// `personas/<personaKey>/reminder_defaults.yaml`，并要求
/// 「`04` §4.2.1 目录白名单要加这一项」——所以它必须被白名单认可，
/// 只是**不得**被当成 [MemoryArea]（那样会被 `MemoryStore` 的校验器要求
/// 一个 `type`，而给设置编一个假 type 比为它单列一条更糟）。
const String kPersonaSettingsFile = 'reminder_defaults.yaml';

/// 路径 jail 的判定结果。拒绝时**必须**给出稳定原因码，便于把负例写成测试。
enum MemoryPathVerdict {
  ok,

  /// 空串、NUL、非 UTF-8 可表示字符。
  emptyOrNul,

  /// 绝对路径（`/` 开头或 Windows 盘符）。
  absolute,

  /// 含 `..` 段。
  parentTraversal,

  /// 含点目录（`.git` / `.trash` / `.backup` 等任意点开头的段）。
  dottedSegment,

  /// 第一段不是合法的 personaKey（或不在白名单里）。
  personaNotAllowed,

  /// 不在 §4.2.1 的目录白名单内。
  notInWhitelist,

  /// 嵌套层级超出允许（`journal/revisions/` 之外不许两级嵌套）。
  tooDeep,

  /// realpath 越界（符号链接或绑定挂载把目标带出了记忆根）。
  escapesRoot,

  /// 最终段文件名不匹配 `^[A-Za-z0-9_-]+\.md$`（契约 `09` §9.2.4）。
  ///
  /// 段结构挡不住「用一个畸形文件名绕过段检查」：含空格、含第二个点、扩展名
  /// 不是 `.md`、含非 ASCII 字符的名字都能过前四条判据。这里把它们一次归到
  /// 同一个码上，调用方不必分辨是哪一种畸形。
  ///
  /// **排在结构判定之后**：`episodes/a/b.md` 是 `tooDeep` 而不是本值——
  /// 「路径结构不对」比「文件名不对」更靠前，换序会让既有负例改判。
  invalidFileName,
}

/// 一次判定：结论 + 原因码。用值对象而不是抛异常，因为调用方需要把
/// 「为什么拒」写进裁减审计（§4.2.4 的降级事实不得静默）。
class MemoryPathCheck {
  const MemoryPathCheck(this.verdict, {this.normalized = ''});

  final MemoryPathVerdict verdict;

  /// 规范化后的相对路径（仅在 [verdict] == ok 时有意义）。
  final String normalized;

  bool get ok => verdict == MemoryPathVerdict.ok;
}

/// 回收站目录（`.trash/`）的路径值对象（G4-3，契约 `09` §9.7.2）。
///
/// 它**不是**心智对象：不在 [MemoryArea] 里，不在
/// [MemoryWhitelist.allowedTopLevelNames] 里，[MemoryPathJail.check] 也照旧
/// 拒绝点开头段。回收站只需要三件事——允许存在、接受删除投递、到期清理，
/// 不需要被心智读写看见；所以它单独成一个类型，只由
/// [MemoryPathJail.trashPathFor] 产出，别的路径一律拿不到它。
class MemoryTrash {
  const MemoryTrash._({required this.personaKey, required this.path});

  /// 所属 persona。
  final String personaKey;

  /// 该 persona 回收站内某个位置的绝对路径（默认就是回收站根）。
  final String path;

  /// 回收站段名。点开头，所以常规校验天然拒绝它。
  static const String segment = '.trash';
}

/// 目录白名单 + 路径 jail。
class MemoryPathJail {
  MemoryPathJail({
    required this.personasRoot,
    required this.allowedPersonaKeys,
  });

  /// `filesDir/personas` 的绝对路径。
  final String personasRoot;

  /// 当前 pack 内的 persona key 集合（§4.3.5 第 4 条）。
  final Set<String> allowedPersonaKeys;

  static const int _maxDepth = 4; // persona / area / [revisions] / [objectId] / file

  /// 最终段文件名的固定正则（契约 `09` §9.2.4）：**恰好一个点、点在结尾、
  /// 点前只允许字母数字下划线连字符**。
  ///
  /// 三个「不许放宽」的口径，写在常量旁边免得后来人顺手改宽：
  /// 1. 不写成「只查有没有空格」——含第二个点、扩展名不对、非 ASCII 都会被漏；
  /// 2. 不把 `.corrupt-` 之类加进字符集——隔离件的名字由 store 直接 rename
  ///    出来，不经过这里（见 [check] 的说明），把畸形名收进白名单等于给它们
  ///    开一条写入口；
  /// 3. 只判最终段，不判中间段：中间段是 objectId，它的字符集由白名单与结构
  ///    判定管，混在一起会让 `journal/revisions/a.b/1.md` 的报错码错位。
  static final RegExp _fileNamePattern = RegExp(r'^[A-Za-z0-9_-]+\.md$');

  /// 文件名闸门：通过返回 null，不通过返回 [MemoryPathVerdict.invalidFileName]。
  ///
  /// **只在两个「目录类通过点」调用**（两段目录路径、四段 revision 路径）。
  /// 另外三个通过点的名字已由白名单写死（顶层单文件、`journal/events.md` 与
  /// `journal/import-audit.md`、`reminder_defaults.yaml`），在那里再判一次
  /// 只会误伤 `.yaml` 与白名单固定名——它们天然豁免。
  ///
  /// 抽成纯函数而不是内联两次：两处判定必须是**同一份**口径，否则「同一个
  /// 文件名在 episodes 下被拒、在 journal/revisions 下被放行」这种裂缝迟早出现。
  static MemoryPathVerdict? _fileNameVerdict(String fileName) =>
      _fileNamePattern.hasMatch(fileName)
      ? null
      : MemoryPathVerdict.invalidFileName;

  /// 判定一条相对 persona 根的目标路径是否可以写入。
  ///
  /// [personaKey] 与 [relative] 由调用方分别给出：personaKey 走白名单，
  /// relative 走目录白名单——两者分开判，避免「把 personaKey 拼进路径后
  /// 再整体求值」时出现 `..` 逃逸。
  MemoryPathCheck check(String personaKey, String relative) {
    // ---- 第 4 条先做：personaKey 必须精确匹配白名单 ----
    if (personaKey.isEmpty || allowedPersonaKeys.isEmpty) {
      return const MemoryPathCheck(MemoryPathVerdict.personaNotAllowed);
    }
    if (!allowedPersonaKeys.contains(personaKey)) {
      return const MemoryPathCheck(MemoryPathVerdict.personaNotAllowed);
    }
    // personaKey 自身也不许含路径分隔符或点段——否则白名单可被绕过。
    if (personaKey.contains('/') ||
        personaKey.contains(r'\') ||
        personaKey.contains('..') ||
        personaKey.startsWith('.')) {
      return const MemoryPathCheck(MemoryPathVerdict.personaNotAllowed);
    }

    // ---- 第 1 条：字符串规范化 ----
    if (relative.isEmpty) {
      return const MemoryPathCheck(MemoryPathVerdict.emptyOrNul);
    }
    if (relative.contains('\u0000')) {
      return const MemoryPathCheck(MemoryPathVerdict.emptyOrNul);
    }
    final String unified = relative.replaceAll(r'\', '/');
    if (unified.startsWith('/')) {
      return const MemoryPathCheck(MemoryPathVerdict.absolute);
    }
    // Windows 盘符形态（`C:...` / `c:/...`）。
    if (RegExp(r'^[A-Za-z]:').hasMatch(unified)) {
      return const MemoryPathCheck(MemoryPathVerdict.absolute);
    }

    final List<String> rawSegments = unified.split('/');
    final List<String> segments = <String>[];
    for (final String segment in rawSegments) {
      if (segment.isEmpty || segment == '.') continue;
      if (segment == '..') {
        return const MemoryPathCheck(MemoryPathVerdict.parentTraversal);
      }
      // 任意点开头的段一律拒（`.git`、`.backup`、`.hidden`）。
      //
      // `.trash` 也在这条分支里，**不是漏写，是刻意的**：回收站是删除动作的
      // 目的地，不是心智路径。普通读写一旦能穿过这里，模型就能把回收站内容
      // 当记忆读回来、「删除」也就成了改个目录继续可见。投递与清理走
      // [trashPathFor] 这条单向通道（契约 `09` §9.7.2：不进心智路径白名单、
      // 不接受写入路径校验，只接受删除动作投递）。
      if (segment.startsWith('.')) {
        return const MemoryPathCheck(MemoryPathVerdict.dottedSegment);
      }
      segments.add(segment);
    }
    if (segments.isEmpty) {
      return const MemoryPathCheck(MemoryPathVerdict.emptyOrNul);
    }

    // ---- 第 3 条：目录白名单 ----
    //
    // **伙伴域设置文件先放行**（[kPersonaSettingsFile]）：它是 persona 根下的
    // 顶层单文件，不是心智对象，因此不在 [MemoryArea] 里。
    //
    // 首版漏了这一条分支——[scanViolations] 放行了它，
    // 但 `check()` 只认 [MemoryArea]，于是**任何读写它的代码都拿到
    // `notInWhitelist`**。表现是「默认值永远存不进去」，
    // 而错误码看起来像路径写错了（2026-11-04 由
    // `persona_settings_store_test` 抓到）。
    if (segments.length == 1 &&
        MemoryWhitelist.allowedSettingsFiles.contains(segments.first)) {
      return MemoryPathCheck(
        MemoryPathVerdict.ok,
        normalized: segments.first,
      );
    }

    final MemoryArea? area = MemoryArea.bySegment(segments.first);
    if (area == null) {
      return const MemoryPathCheck(MemoryPathVerdict.notInWhitelist);
    }

    if (area.isFile) {
      // 顶层单文件（SOUL.md / MEMORY.md / self_state.md）：只能恰好一层。
      if (segments.length != 1) {
        return const MemoryPathCheck(MemoryPathVerdict.tooDeep);
      }
      return MemoryPathCheck(MemoryPathVerdict.ok, normalized: segments.join('/'));
    }

    // 目录类：至少是一个文件（两层），最多见下方分支。
    if (segments.length == 1) {
      // 指向目录本身不是一次合法的「写对象」调用。
      return const MemoryPathCheck(MemoryPathVerdict.notInWhitelist);
    }

    if (area == MemoryArea.journal) {
      // journal 允许三种形态：
      //   journal/events.md                       （2 段）
      //   journal/import-audit.md                 （2 段，导入管线自写的审计件）
      //   journal/revisions/<objectId>/<rev>.md   （4 段）
      //
      // 三种形态都必须在这里显式放行，只加 [MemoryWhitelist.allowedInJournal]
      // 是不够的：那张表管的是「目录里能不能存在」，这里管的是「能不能写」，
      // 两边漏一边就出现「自己写的文件自己判越界」。
      if (segments.length == 2) {
        if (!MemoryWhitelist.allowedInJournal.contains(segments[1])) {
          return const MemoryPathCheck(MemoryPathVerdict.notInWhitelist);
        }
        return MemoryPathCheck(
          MemoryPathVerdict.ok,
          normalized: segments.join('/'),
        );
      }
      if (segments.length == 4 && segments[1] == 'revisions') {
        // 结构判定已全部通过，最后才看文件名：`<rev>.md` 的字符集由同一份
        // 正则兜住（`3.md` 过、`3 (1).md` 不过）。
        final MemoryPathVerdict? fileName = _fileNameVerdict(segments.last);
        if (fileName != null) return MemoryPathCheck(fileName);
        return MemoryPathCheck(
          MemoryPathVerdict.ok,
          normalized: segments.join('/'),
        );
      }
      return const MemoryPathCheck(MemoryPathVerdict.tooDeep);
    }

    // 其余五个 L3 目录与 self_narrative：恰好两层（目录/文件）。
    if (segments.length != 2) {
      return const MemoryPathCheck(MemoryPathVerdict.tooDeep);
    }
    if (segments.length > _maxDepth) {
      return const MemoryPathCheck(MemoryPathVerdict.tooDeep);
    }
    // **结构判定全部过完才判文件名**：`episodes/a/b.md` 到不了这里（上面已
    // 按 tooDeep 返回），所以它报的仍是 tooDeep 而不是 invalidFileName。
    final MemoryPathVerdict? fileName = _fileNameVerdict(segments.last);
    if (fileName != null) return MemoryPathCheck(fileName);
    return MemoryPathCheck(MemoryPathVerdict.ok, normalized: segments.join('/'));
  }

  /// 校验用户共享域下的相对路径（仅允许 `portrait/<filename>.md`）。
  MemoryPathCheck checkUserRelative(String relative) {
    if (relative.isEmpty || relative.contains('\u0000')) {
      return const MemoryPathCheck(MemoryPathVerdict.emptyOrNul);
    }
    final String unified = relative.replaceAll(r'\', '/');
    if (unified.startsWith('/') || RegExp(r'^[A-Za-z]:').hasMatch(unified)) {
      return const MemoryPathCheck(MemoryPathVerdict.absolute);
    }
    final List<String> segments = <String>[];
    for (final String segment in unified.split('/')) {
      if (segment.isEmpty || segment == '.') continue;
      if (segment == '..') {
        return const MemoryPathCheck(MemoryPathVerdict.parentTraversal);
      }
      if (segment.startsWith('.')) {
        return const MemoryPathCheck(MemoryPathVerdict.dottedSegment);
      }
      segments.add(segment);
    }
    if (segments.length != 2 || segments.first != MemoryArea.portrait.segment) {
      return const MemoryPathCheck(MemoryPathVerdict.notInWhitelist);
    }
    final MemoryPathVerdict? fileName = _fileNameVerdict(segments.last);
    if (fileName != null) return MemoryPathCheck(fileName);
    return MemoryPathCheck(
      MemoryPathVerdict.ok,
      normalized: segments.join('/'),
    );
  }

  /// 校验用户共享域目标路径不通过符号链接逃逸 [userRoot]。
  Future<MemoryPathVerdict> checkUserRealPath(
    String userRoot,
    String normalizedRelative,
  ) async {
    try {
      final Directory root = Directory(userRoot);
      if (!await root.exists()) return MemoryPathVerdict.escapesRoot;
      final String rootReal = await root.resolveSymbolicLinks();
      final String target = p.join(userRoot, normalizedRelative);
      FileSystemEntity probe = File(target);
      String candidate = target;
      int guard = 0;
      while (!await probe.exists() && guard < 32) {
        final String parent = p.dirname(candidate);
        if (parent == candidate) break;
        candidate = parent;
        probe = Directory(candidate);
        guard++;
      }
      if (!await probe.exists()) return MemoryPathVerdict.escapesRoot;
      final String candidateReal = await probe.resolveSymbolicLinks();
      final String relative = p.relative(candidateReal, from: rootReal);
      if (p.isAbsolute(relative)) return MemoryPathVerdict.escapesRoot;
      final List<String> parts = p.split(relative);
      if (parts.isNotEmpty && parts.first == '..') {
        return MemoryPathVerdict.escapesRoot;
      }
      return MemoryPathVerdict.ok;
    } on FileSystemException {
      return MemoryPathVerdict.escapesRoot;
    }
  }

  /// 第 2 条：realpath 越界检查。**必须在 [check] 通过之后调用。**
  ///
  /// 对「目标最近存在的祖先」求 realpath，与 realpath(personasRoot) 求相对；
  /// 结果以 `..` 开头或是绝对路径即判越界。这个顺序（先找存在祖先再求值）
  /// 是为了让不存在的目标也能被检查——直接对不存在的路径求 realpath 会抛。
  Future<MemoryPathVerdict> checkRealPath(
    String personaKey,
    String normalizedRelative,
  ) async {
    try {
      final Directory root = Directory(personasRoot);
      if (!await root.exists()) return MemoryPathVerdict.escapesRoot;
      final String rootReal = await root.resolveSymbolicLinks();
      final String target = p.join(personasRoot, personaKey, normalizedRelative);

      // 向上找最近存在的祖先。
      FileSystemEntity probe = File(target);
      String candidate = target;
      int guard = 0;
      while (!await probe.exists() && guard < 32) {
        final String parent = p.dirname(candidate);
        if (parent == candidate) break;
        candidate = parent;
        probe = Directory(candidate);
        guard++;
      }
      if (!await probe.exists()) return MemoryPathVerdict.escapesRoot;

      final String candidateReal = await probe.resolveSymbolicLinks();
      final String relative = p.relative(candidateReal, from: rootReal);
      if (p.isAbsolute(relative)) {
        // 不同盘符/根：一定越界。
        return MemoryPathVerdict.escapesRoot;
      }
      final List<String> parts = p.split(relative);
      if (parts.isNotEmpty && parts.first == '..') {
        return MemoryPathVerdict.escapesRoot;
      }
      return MemoryPathVerdict.ok;
    } on FileSystemException {
      // 解析失败（权限、坏链接）按越界处理：fail-closed。
      return MemoryPathVerdict.escapesRoot;
    }
  }

  /// 一步到位：白名单 + realpath。写入路径的唯一入口。
  Future<MemoryPathCheck> validate(
    String personaKey,
    String relative,
  ) async {
    final MemoryPathCheck structural = check(personaKey, relative);
    if (!structural.ok) return structural;
    final MemoryPathVerdict realVerdict = await checkRealPath(
      personaKey,
      structural.normalized,
    );
    if (realVerdict != MemoryPathVerdict.ok) {
      return MemoryPathCheck(realVerdict);
    }
    return structural;
  }

  /// 回收站路径的唯一通道（G4-3，契约 `09` §9.7.2）。
  ///
  /// 这是 [check] 的**单向例外**：只有「投递到回收站」与「到期清理」能拿到
  /// 回收站路径，普通读写仍然走 [check]/[validate] 并继续拒点开头段。
  /// 返回的 [MemoryTrash] 不参与 [MemoryArea] 判定，也不被 [scanViolations]
  /// 当成心智对象。
  ///
  /// [subPath] 为空表示回收站根；非空时逐段校验（拒 `..`、绝对路径、NUL、
  /// 点开头段），并再确认拼出的路径仍在回收站根之下——这条路径最终会用于
  /// 文件系统删除，宁可在这里多判一次。
  MemoryTrash trashPathFor(String personaKey, {String subPath = ''}) {
    if (personaKey.isEmpty ||
        allowedPersonaKeys.isEmpty ||
        !allowedPersonaKeys.contains(personaKey) ||
        personaKey.contains('/') ||
        personaKey.contains(r'\') ||
        personaKey.contains('..') ||
        personaKey.startsWith('.')) {
      throw ArgumentError.value(personaKey, 'personaKey', 'not in whitelist');
    }

    final List<String> segments = <String>[];
    if (subPath.isNotEmpty) {
      if (subPath.contains('\u0000')) {
        throw ArgumentError.value(subPath, 'subPath', 'contains NUL');
      }
      final String unified = subPath.replaceAll(r'\', '/');
      if (unified.startsWith('/') || RegExp(r'^[A-Za-z]:').hasMatch(unified)) {
        throw ArgumentError.value(subPath, 'subPath', 'absolute');
      }
      for (final String segment in unified.split('/')) {
        if (segment.isEmpty || segment == '.') continue;
        if (segment == '..' || segment.startsWith('.')) {
          throw ArgumentError.value(subPath, 'subPath', 'unsafe segment');
        }
        segments.add(segment);
      }
    }

    final String root = p.normalize(
      p.join(personasRoot, personaKey, MemoryTrash.segment),
    );
    final String full = p.normalize(p.joinAll(<String>[root, ...segments]));
    if (full != root && !p.isWithin(root, full)) {
      throw ArgumentError.value(subPath, 'subPath', 'escapes trash root');
    }
    return MemoryTrash._(personaKey: personaKey, path: full);
  }
}

/// 白名单目录清单（供 M7 的目录扫描断言用）。
///
/// 判据：persona 根下除了这些条目，不得出现任何其他目录或文件。
abstract final class MemoryWhitelist {
  static List<String> get allowedTopLevelNames =>
      MemoryArea.values.map((MemoryArea a) => a.segment).toList(growable: false);

  /// `journal/` 下允许的子条目。
  ///
  /// 三项的分工（契约 `09` §9.2.2）：`events.md` 是崩溃恢复的唯一依据，
  /// `revisions` 存 after 快照，`import-audit.md` 是**导入管线自己写的**
  /// 只读审计件（不进包、不进对账、不进水位的输入）。
  ///
  /// 第三项是补漏：写入口（`lib/bundle/bundle_importer.dart::_writeAuditDigest`）
  /// 一直在写它，而白名单没认账，于是**每导一次，巡检第 5 项就永久报一条
  /// 越界**（2026-11-07 起就有的假阳性，2026-11-17 终审 MAJOR-2 定性）。
  /// 修法是让白名单认账，不是让写入口搬走：搬走要动导出/导入两侧与既有
  /// 设备证据，收益只是省一条白名单。
  static const List<String> allowedInJournal = <String>[
    'events.md',
    'revisions',
    'import-audit.md',
  ];

  /// persona 根下允许的**非心智对象**顶层文件。
  ///
  /// 现在只有一项（伙伴域设置，契约 `12` §12.4.1 定的物理位置）。
  /// 单独成表而不是塞进 [MemoryArea]：白名单要认可它「可以存在」，
  /// 但校验器不能把它当成心智对象（见 [kPersonaSettingsFile] 的说明）。
  static const Set<String> allowedSettingsFiles = <String>{kPersonaSettingsFile};

  /// 扫描一个 persona 目录，返回不在白名单里的条目（相对路径）。
  ///
  /// 空列表才合规。这是 M7 的唯一判据实现：**扫描而不是信任**。
  static List<String> scanViolations(Directory personaDir) {
    if (!personaDir.existsSync()) return const <String>[];
    final List<String> violations = <String>[];
    for (final FileSystemEntity entity in personaDir.listSync(
      followLinks: false,
    )) {
      final String name = p.basename(entity.path);
      // **回收站先放行**：`.trash/` 允许存在，但不是心智对象（契约 `09`
      // §9.7.2）。它不进 [allowedTopLevelNames]，所以巡查不能拿「不在白名单」
      // 去报它——否则每删一次对象，M7 巡检就永久多一条假越界。它能不能被
      // 读写由 [MemoryPathJail.check] 管（仍然拒），这里只管「能不能存在」。
      if (entity is Directory && name == MemoryTrash.segment) continue;
      // **设置文件先放行**：它是顶层单文件，不在 MemoryArea 里。
      if (entity is File && allowedSettingsFiles.contains(name)) continue;
      final MemoryArea? area = MemoryArea.bySegment(name);
      if (area == null) {
        violations.add(name);
        continue;
      }
      // 类型必须与白名单一致：SOUL.md 是文件，episodes/ 是目录。
      final bool isDir = entity is Directory;
      if (area.isDirectory && !isDir) {
        violations.add(name);
        continue;
      }
      if (area.isFile && isDir) {
        violations.add(name);
        continue;
      }
      if (area == MemoryArea.journal && isDir) {
        for (final FileSystemEntity child in (entity).listSync(
          followLinks: false,
        )) {
          final String childName = p.basename(child.path);
          if (!allowedInJournal.contains(childName)) {
            violations.add('journal/$childName');
          }
        }
      }
    }
    return violations;
  }
}

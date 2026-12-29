/// folderPath 校验与前缀批量移动（契约 `12` §12.6.1；验收 T13）。
///
/// ## 契约原文
///
/// > `folderPath` 是记录域的**公共组织脊柱**，不属于 `fieldsJson`：统一
/// > `/` 分隔的相对路径，逐段 trim，null 表示未归档；**拒绝空段、`.`、`..`、
/// > 首尾分隔符、非法字符和超深路径**；全角斜杠归一，保留大小写。
///
/// > 文件夹是纯命名路径，不建 folders 表……重命名/移动由写链提供
/// > **确定性前缀批量 UPDATE**，具备路径边界匹配、原子性、幂等账本和
/// > 命中/未动计数回执。
///
/// ## 为什么「拒绝」而不是「尽量修好」
///
/// 静默修正会让路径语义漂移，而路径是**用户可见的组织结构**。
/// 用户看到「技术／Flutter」被存成「技术/Flutter」是合理的（全角归一
/// 是契约明写的）；但看到「技术//Flutter」被悄悄修成「技术/Flutter」，
/// 就分不清「是我打错了」还是「软件改了我的输入」。
///
/// 所以：**能确定性归一的归一（全角斜杠、反斜杠、逐段 trim），
/// 需要猜的拒绝（空段、`.`、`..`）**。
///
/// ## 前缀边界为什么是独立判据
///
/// `/技术` 是 `/技术/Flutter` 的前缀，但**不是** `/技术栈` 的前缀。
/// 少了这个边界判断，重命名「技术」目录会把「技术栈」里的记录也搬走——
/// 用户会发现「我没动那个目录，里面的东西却跑了」。
library;

/// folderPath 校验的错误闭集（**稳定码**）。
enum FolderPathError {
  /// 空段（`a//b`、`/技术`、`技术/`）。
  emptySegment('record-folder-empty-segment'),

  /// `.` 段。
  dotSegment('record-folder-dot-segment'),

  /// `..` 段（**拒绝，不做「向上走一级」的解释**）。
  parentSegment('record-folder-parent-segment'),

  /// 非法字符（Windows 与 URL 共同禁用的那批 + 控制字符）。
  illegalCharacter('record-folder-illegal-character'),

  /// 单段过长。
  segmentTooLong('record-folder-segment-too-long'),

  /// 层级过深。
  tooDeep('record-folder-too-deep');

  const FolderPathError(this.wire);

  final String wire;

  static const List<String> allWires = <String>[
    'record-folder-empty-segment',
    'record-folder-dot-segment',
    'record-folder-parent-segment',
    'record-folder-illegal-character',
    'record-folder-segment-too-long',
    'record-folder-too-deep',
  ];
}

/// 一次 folderPath 规范化的结果。
class FolderPathResult {
  const FolderPathResult({required this.path, this.error, this.segment});

  /// 规范化后的路径（`null` = 未归档）。校验失败时也为 null。
  final String? path;

  /// 失败原因（成功时为 null）。
  final FolderPathError? error;

  /// 出问题的段（供回执指明「哪一段不对」）。
  final String? segment;

  bool get ok => error == null;

  Map<String, Object?> toJson() => <String, Object?>{
    'ok': ok,
    'path': path,
    if (error != null) 'code': error!.wire,
    if (segment != null) 'segment': segment,
  };
}

/// folderPath 规范化器（T13 的判据本体）。
///
/// **幂等**：`normalize(normalize(x).path).path == normalize(x).path`。
/// 这条纪律让「写链规范化一次、导出再规范化一次」不会产生两个形态。
abstract final class FolderPathRules {
  /// 最大层级数。超过即拒绝：极深路径在移动端无法展示，也不会是用户本意。
  static const int maxDepth = 16;

  /// 单段最大字符数。
  static const int maxSegmentLength = 120;

  /// 未归档目录名（导出布局用，**不是合法输入值**）。
  static const String unfiledSegment = '未归档';

  /// 非法字符：Windows 保留字符 + 常见 URL 危险字符 + 控制字符。
  static final RegExp illegalChars = RegExp(r'[<>:"|?*\x00-\x1F\x7F]');

  /// 规范化。
  ///
  /// 顺序：
  /// 1. **全角斜杠与反斜杠归一**（用户从聊天工具粘贴时常见）；
  /// 2. 按 `/` 分段，逐段 trim；
  /// 3. 全空 → 未归档（`null`，**不是错误**：`/` 与 `//` 等价于没给路径）；
  /// 4. 有任何空段 → 拒绝（此时有真实段，空段就是明确错误）；
  /// 5. `.` / `..` → 拒绝；
  /// 6. 非法字符 / 单段过长 / 过深 → 拒绝；
  /// 7. 保留大小写（大小写折叠会让「技术/Flutter」与「技术/flutter」合并）。
  static FolderPathResult normalize(String? raw) {
    if (raw == null) return const FolderPathResult(path: null);

    final String unified = raw.replaceAll('／', '/').replaceAll(r'\', '/');
    if (unified.trim().isEmpty) return const FolderPathResult(path: null);

    final List<String> segments = <String>[];
    for (final String rawSegment in unified.split('/')) {
      final String segment = rawSegment.trim();
      if (segment.isEmpty) {
        segments.add('');
        continue;
      }
      if (segment == '.') {
        return FolderPathResult(
          path: null,
          error: FolderPathError.dotSegment,
          segment: segment,
        );
      }
      if (segment == '..') {
        return FolderPathResult(
          path: null,
          error: FolderPathError.parentSegment,
          segment: segment,
        );
      }
      if (illegalChars.hasMatch(segment)) {
        return FolderPathResult(
          path: null,
          error: FolderPathError.illegalCharacter,
          segment: segment,
        );
      }
      if (segment.length > maxSegmentLength) {
        return FolderPathResult(
          path: null,
          error: FolderPathError.segmentTooLong,
          segment: segment,
        );
      }
      segments.add(segment);
    }

    // 全分隔符/全空白（`/`、` / `、`//`）等价于未给出路径：未归档，不是错误。
    if (segments.every((String s) => s.isEmpty)) {
      return const FolderPathResult(path: null);
    }
    // 只要还有真实段，空段就是明确的路径错误（`/技术`、`技术/`、`a//b`）。
    if (segments.any((String s) => s.isEmpty)) {
      return const FolderPathResult(
        path: null,
        error: FolderPathError.emptySegment,
      );
    }
    if (segments.length > maxDepth) {
      return const FolderPathResult(
        path: null,
        error: FolderPathError.tooDeep,
      );
    }

    return FolderPathResult(path: segments.join('/'));
  }

  /// 导出用目录段序列（空路径落 [unfiledSegment]）。
  static List<String> exportSegments(String? normalized) {
    if (normalized == null || normalized.isEmpty) {
      return const <String>[unfiledSegment];
    }
    return normalized.split('/');
  }

  /// **[prefix] 是否是 [path] 的严格前缀**（用于目录重命名的边界匹配）。
  ///
  /// `/技术` 是 `/技术/Flutter` 的前缀，但**不是** `/技术栈` 的前缀。
  /// 这条判据是「重命名技术目录不会误伤技术栈目录」的唯一保障。
  static bool isPrefixOf(String prefix, String path) {
    if (prefix.isEmpty) return false;
    if (path == prefix) return false; // 严格前缀：自己不算自己的前缀。
    if (!path.startsWith(prefix)) return false;
    return path.length > prefix.length && path[prefix.length] == '/';
  }
}

/// 一次前缀批量移动的计划（**纯数据，不含写库动作**）。
class FolderMovePlan {
  const FolderMovePlan({
    required this.fromPath,
    required this.toPath,
    required this.hits,
    required this.untouched,
    required this.moves,
    this.error,
  });

  /// 源目录（规范化后）。
  final String fromPath;

  /// 目标目录（规范化后；`null` = 移回未归档）。
  final String? toPath;

  /// 命中条数（**真正会被移动的记录数**）。
  final int hits;

  /// 未动条数（同 type 下、不在该前缀下的记录数）。
  final int untouched;

  /// 逐条的目标路径（recordId → 新 folderPath）。
  final Map<String, String?> moves;

  /// 路径校验失败时的错误（此时 `moves` 为空）。
  final FolderPathError? error;

  bool get ok => error == null;

  bool get isNoop => hits == 0;

  Map<String, Object?> toJson() => <String, Object?>{
    'ok': ok,
    'from': fromPath,
    'to': toPath,
    'hits': hits,
    'untouched': untouched,
    if (error != null) 'code': error!.wire,
  };
}

/// 前缀批量移动规划器（T13 的「原子 + 命中/未动计数」判据）。
///
/// **纯逻辑**：输入是「同 type 下所有记录的 (id, folderPath)」，
/// 输出是「该移动谁、各自移到哪」。写库由调用方在**一个事务**里执行
/// （`FolderMovePlan.moves` 要么全成、要么全不成）。
abstract final class FolderMovePlanner {
  /// 规划一次前缀批量移动。
  ///
  /// [from] 是源目录（**会被规范化**：用户可能粘了全角斜杠）。
  /// [to] 是目标目录（可为 null = 移回未归档）。
  /// [records] 是同 type 下全部记录的 (id → folderPath)。
  ///
  /// 判据：
  /// 1. **边界匹配**：只有 `from` 的严格前缀命中（`/技术栈` 不算 `/技术`）；
  /// 2. **原子**：计划是一个整体，调用方在一个事务里执行；
  /// 3. **命中/未动计数**：两者都报，让用户知道「动了多少、没动多少」。
  static FolderMovePlan plan({
    required String from,
    required String? to,
    required Map<String, String?> records,
  }) {
    final FolderPathResult normalizedFrom = FolderPathRules.normalize(from);
    if (!normalizedFrom.ok || normalizedFrom.path == null) {
      return FolderMovePlan(
        fromPath: from,
        toPath: null,
        hits: 0,
        untouched: records.length,
        moves: const <String, String?>{},
        error: normalizedFrom.error ?? FolderPathError.emptySegment,
      );
    }
    final String fromPath = normalizedFrom.path!;

    final FolderPathResult normalizedTo = FolderPathRules.normalize(to);
    if (!normalizedTo.ok) {
      return FolderMovePlan(
        fromPath: fromPath,
        toPath: null,
        hits: 0,
        untouched: records.length,
        moves: const <String, String?>{},
        error: normalizedTo.error,
      );
    }
    final String? toPath = normalizedTo.path;

    final Map<String, String?> moves = <String, String?>{};
    int untouched = 0;
    for (final MapEntry<String, String?> e in records.entries) {
      final String? path = e.value;
      if (path == null) {
        untouched++;
        continue;
      }
      if (!FolderPathRules.isPrefixOf(fromPath, path)) {
        // 也包括「path == fromPath 本身」：目录名与记录路径同名的情形下，
        // 那条记录就是该目录**自己**（不是它的子项），不该被移动。
        untouched++;
        continue;
      }
      // 子项：把前缀替换成目标目录。
      final String rest = path.substring(fromPath.length + 1);
      moves[e.key] = toPath == null ? rest : '$toPath/$rest';
    }

    return FolderMovePlan(
      fromPath: fromPath,
      toPath: toPath,
      hits: moves.length,
      untouched: untouched,
      moves: moves,
    );
  }
}

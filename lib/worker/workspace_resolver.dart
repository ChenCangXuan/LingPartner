/// 把「用户/模型写的工作区说法」归一成登记表里的引擎工作区 id。
///
/// ## 为什么要有这一层
///
/// 派活工具的 workspace 入参在现实里是三种写法混着来的：引擎工作区 id
/// （eng-ws-a）、磁盘路径（C:\Projects\DSHPartner）、人起的区短名（dev）。
/// 旧实现只认第一种，于是「用户说区名」和「用户说路径」两种说法必然落空，
/// 而且落空时只回一句「没有登记行」——模型不知道该改用哪个说法。
///
/// ## 口径
///
/// **纯函数**：不查库、不看时钟、不读配置、不碰全局状态。登记表由调用方查好
/// 传进来（一串工作区登记条目），本文件只做归一与比对。
///
/// **先精确后模糊，命中即停**（四级）：
/// ① 引擎工作区 id 全等 → ② 归一化路径全等 → ③ 区短名全等 → ④ 路径末段名全等。
/// 每一级命中多条就判歧义、**不猜**；四级全不中才判未命中。
library;

import 'partner_workspace_store.dart';

/// 路径归一化：去首尾空白；统一成正斜杠；折叠重复分隔符；去掉 Windows 长路径
/// 前缀；整串转小写；去掉尾部斜杠（但保留盘符根）。
///
/// **为什么整串转小写**：Windows 盘符与路径大小写不敏感，而登记行里的路径
/// 与模型写的路径大小写常常不一致（DevEnv 与 devenv）。不做归一，「同一个
/// 目录」会被判成两个区。
///
/// 空串原样返回空串（调用方据此判定「没有路径可比」）。
String normalizeWorkspacePath(String raw) {
  String text = raw.trim();
  if (text.isEmpty) return '';
  // 反斜杠统一成正斜杠（Windows 两种写法都常见）。
  text = text.replaceAll('\\', '/');
  // 去掉 Windows 长路径前缀（\?\ 与 //?/）。反斜杠已统一，前缀形态是 //?/。
  if (text.startsWith('//?/')) {
    text = text.substring(4);
  } else if (text.startsWith('/?/')) {
    text = text.substring(3);
  }
  // 折叠重复分隔符。
  text = text.replaceAll(RegExp(r'/{2,}'), '/');
  // 整串小写（含盘符）。
  text = text.toLowerCase();
  // 去尾部斜杠，但保留根：c:/ 与 /。
  if (text.length > 1 && text.endsWith('/')) {
    final int colon = text.indexOf(':');
    final bool isDriveRoot = colon > 0 && text.substring(colon + 1) == '/';
    if (!isDriveRoot) {
      text = text.substring(0, text.length - 1);
    }
  }
  return text;
}

/// 取路径的末段名（用于「只说了目录名」的模糊匹配）。
///
/// 归一化后的串按斜杠切开取最后一段；空串返回空串。
String workspacePathBasename(String raw) {
  final String text = normalizeWorkspacePath(raw);
  if (text.isEmpty) return '';
  final int slash = text.lastIndexOf('/');
  if (slash < 0) return text;
  return text.substring(slash + 1);
}

/// 候选（给人看的清单项）。
class WorkspaceCandidate {
  const WorkspaceCandidate({
    required this.engineWorkspaceId,
    required this.key,
    required this.path,
    required this.duty,
  });

  /// 引擎工作区 id（寻址用这个）。
  final String engineWorkspaceId;

  /// 人起的区短名。
  final String key;

  /// 磁盘路径。
  final String path;

  /// 一句话职责。
  final String duty;

  Map<String, Object?> toJson() => <String, Object?>{
    'engineWorkspaceId': engineWorkspaceId,
    'key': key,
    'path': path,
    'duty': duty,
  };
}

/// 解析结论（三种互斥）。
sealed class WorkspaceResolution {
  const WorkspaceResolution();
}

/// 命中唯一：可以按 entry 的引擎 id 继续派活。
class WorkspaceResolved extends WorkspaceResolution {
  const WorkspaceResolved({required this.entry, required this.matchedBy});

  final WorkspaceEntry entry;

  /// 命中方式：engine-id | path | key | basename | default | sole。
  final String matchedBy;
}

/// 命中多条：**不猜**，把候选交回去让人选。
class WorkspaceAmbiguous extends WorkspaceResolution {
  const WorkspaceAmbiguous({required this.input, required this.candidates});

  /// 原始说法。
  final String input;

  final List<WorkspaceCandidate> candidates;
}

/// 一条都没命中（含「输入为空且没有可用默认区」）。
class WorkspaceUnresolved extends WorkspaceResolution {
  const WorkspaceUnresolved({
    required this.input,
    required this.candidates,
    required this.emptyInput,
  });

  /// 原始说法（空输入时是空串）。
  final String input;

  /// 全部登记行（给人挑）。
  final List<WorkspaceCandidate> candidates;

  /// 输入是不是本来就为空（空输入与「说了但没找到」是两回事）。
  final bool emptyInput;
}

/// 把登记行变成候选清单。
List<WorkspaceCandidate> workspaceCandidatesOf(List<WorkspaceEntry> entries) =>
    <WorkspaceCandidate>[
      for (final WorkspaceEntry e in entries)
        WorkspaceCandidate(
          engineWorkspaceId: e.engineWorkspaceId,
          key: e.key,
          path: e.path,
          duty: e.duty,
        ),
    ];

/// 解析「用户/模型写的工作区说法」。
///
/// ## 输入为空（去空白后）
///
/// - 恰好一个默认区 → WorkspaceResolved（matchedBy='default'）；
/// - 只有一条登记行 → WorkspaceResolved（matchedBy='sole'）；
/// - 多条且没有默认区 → WorkspaceUnresolved（emptyInput=true，候选是全量）；
/// - 登记表为空 → WorkspaceUnresolved（emptyInput=true，候选为空）。
///
/// ## 输入非空：四级顺序匹配，命中即停
///
/// ① 引擎工作区 id 全等（去空白、大小写不敏感）；
/// ② 归一化路径全等（normalizeWorkspacePath）；
/// ③ 区短名全等（去空白、大小写不敏感）；
/// ④ 路径末段名全等（workspacePathBasename）。
///
/// 每一级命中 1 条 → WorkspaceResolved；命中多条 → WorkspaceAmbiguous
/// （候选是该级命中的那些）；四级全 0 条 → WorkspaceUnresolved
/// （emptyInput=false，候选是全量登记行）。
///
/// defaultEngineId 目前不需要（第一级已经覆盖「说的就是默认区 id」这种情形），
/// 保留是为了将来「默认区别名」之类的扩展不必改签名。
WorkspaceResolution resolveWorkspaceInput({
  required String? input,
  required List<WorkspaceEntry> entries,
  String? defaultEngineId,
}) {
  final String raw = (input ?? '').trim();

  // ---- 输入为空：按登记表现状给一个合法缺省 ----
  if (raw.isEmpty) {
    final List<WorkspaceEntry> defaults = <WorkspaceEntry>[
      for (final WorkspaceEntry e in entries)
        if (e.isDefault) e,
    ];
    if (defaults.length == 1) {
      return WorkspaceResolved(entry: defaults.single, matchedBy: 'default');
    }
    if (entries.length == 1) {
      return WorkspaceResolved(entry: entries.single, matchedBy: 'sole');
    }
    return WorkspaceUnresolved(
      input: '',
      candidates: workspaceCandidatesOf(entries),
      emptyInput: true,
    );
  }

  final String lower = raw.toLowerCase();

  // ---- ① 引擎工作区 id ----
  final List<WorkspaceEntry> byEngineId = <WorkspaceEntry>[
    for (final WorkspaceEntry e in entries)
      if (e.engineWorkspaceId.trim().toLowerCase() == lower) e,
  ];
  if (byEngineId.length == 1) {
    return WorkspaceResolved(entry: byEngineId.single, matchedBy: 'engine-id');
  }
  if (byEngineId.length > 1) {
    return WorkspaceAmbiguous(
      input: raw,
      candidates: workspaceCandidatesOf(byEngineId),
    );
  }

  // ---- ② 归一化路径 ----
  final String normalized = normalizeWorkspacePath(raw);
  if (normalized.isNotEmpty) {
    final List<WorkspaceEntry> byPath = <WorkspaceEntry>[
      for (final WorkspaceEntry e in entries)
        if (normalizeWorkspacePath(e.path) == normalized) e,
    ];
    if (byPath.length == 1) {
      return WorkspaceResolved(entry: byPath.single, matchedBy: 'path');
    }
    if (byPath.length > 1) {
      return WorkspaceAmbiguous(
        input: raw,
        candidates: workspaceCandidatesOf(byPath),
      );
    }
  }

  // ---- ③ 区短名 ----
  final List<WorkspaceEntry> byKey = <WorkspaceEntry>[
    for (final WorkspaceEntry e in entries)
      if (e.key.trim().toLowerCase() == lower) e,
  ];
  if (byKey.length == 1) {
    return WorkspaceResolved(entry: byKey.single, matchedBy: 'key');
  }
  if (byKey.length > 1) {
    return WorkspaceAmbiguous(
      input: raw,
      candidates: workspaceCandidatesOf(byKey),
    );
  }

  // ---- ④ 路径末段名 ----
  final String base = workspacePathBasename(raw);
  if (base.isNotEmpty) {
    final List<WorkspaceEntry> byBase = <WorkspaceEntry>[
      for (final WorkspaceEntry e in entries)
        if (workspacePathBasename(e.path) == base) e,
    ];
    if (byBase.length == 1) {
      return WorkspaceResolved(entry: byBase.single, matchedBy: 'basename');
    }
    if (byBase.length > 1) {
      return WorkspaceAmbiguous(
        input: raw,
        candidates: workspaceCandidatesOf(byBase),
      );
    }
  }

  // ---- 四级都没命中 ----
  //
  // defaultEngineId 保留给将来的扩展（第一级已覆盖「说的就是默认区 id」）。
  return WorkspaceUnresolved(
    input: raw,
    candidates: workspaceCandidatesOf(entries),
    emptyInput: false,
  );
}

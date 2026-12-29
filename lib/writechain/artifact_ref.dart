/// 产物的壳侧解析与读取（契约 `06` §6.2.3、§6.1.2 v2 修订；W1a）。
///
/// `ArtifactRef` 的形状定义在 `payload_hash.dart`（它是 `FrozenStep` 的组成
/// 字段，必须与 `toCanonical()` 同处才不会让 hash 与 ref 漂移）。本文件**不**
/// 重复定义同名类，只补那个形状缺的一半：
/// 1. 路径 jail（`check`）；
/// 2. 文件系统读取 + 壳侧 sha256（`resolve`），**fail-closed**。
///
/// sha256 必须由壳自己从字节算，不采信引擎自报的 hash：引擎与壳同 UID
/// （`01` §1.7），唯一的凭证是壳亲手读过的字节。
library;

import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import 'payload_hash.dart';

/// 产物解析的失败分类。与 `null` 区分开：null 只说"读不到"，枚举说明"为什么"。
enum ArtifactResolveFailure {
  /// 相对路径里含 `..` 段，或规范化后跑出了 jail。
  escapesJail,

  /// 绝对路径（`/x`、`C:\x`、`\\server\share`）。一律拒绝，只认 jail 内相对路径。
  absolutePath,

  /// 规范化后是空路径或就是 `.`（指目录本身，不是文件）。
  emptyPath,

  /// 文件系统里没有这个路径。
  missing,

  /// 路径存在但不是普通文件（目录、设备、断链）。
  notAFile,

  /// 存在、是文件，但打开或读字节失败（权限、锁、IO 错）。
  unreadable,
}

/// 一次 jail 判定的结论。
class ArtifactJailVerdict {
  /// 通过时给出规范化后的**绝对**路径。
  const ArtifactJailVerdict.allowed(String this.absolutePath)
    : failure = null;

  /// 拒绝时给出分类。
  const ArtifactJailVerdict.denied(ArtifactResolveFailure this.failure)
    : absolutePath = null;

  /// 规范化绝对路径（只有通过时非空）。
  final String? absolutePath;

  /// 未通过时的分类（通过时为 null）。
  final ArtifactResolveFailure? failure;

  bool get ok => absolutePath != null;
}

/// 产物引用的壳侧解析与读取（§6.2.3）。纯静态。
abstract final class ArtifactFiles {
  /// 路径是否在 [jailRoot] 之内。
  ///
  /// 判据顺序（任一不过即拒）：
  /// 1. 空串 / 空 jail 根拒；
  /// 2. 绝对路径拒——`File('/etc/x')` 这种形式**完全忽略**父目录 jail，
  ///    放过去 jail 就形同虚设；
  /// 3. 任一段为 `..` 拒——**不**「先规范化再判」：规范化会把越界痕迹消掉；
  /// 4. 按分隔符边界比较（防 `D:/ws2` 被 `D:/ws` 前缀误判命中）。
  ///
  /// 不做大小写折叠：不折叠的方向是保守（可能误拒），不会误放行。
  ///
  /// **符号链接是已知缺口**：这里判的是字面路径，不追链接。是否跟随要由
  /// W1b 按工作区实际能力定，本函数只承诺字面 jail（见报告「未做」）。
  static ArtifactJailVerdict check(String path, {required String jailRoot}) {
    if (path.isEmpty || jailRoot.isEmpty) {
      return const ArtifactJailVerdict.denied(ArtifactResolveFailure.emptyPath);
    }
    final String slashed = path.replaceAll('\\', '/');
    if (_isAbsolute(path) || _isAbsolute(slashed)) {
      return const ArtifactJailVerdict.denied(
        ArtifactResolveFailure.absolutePath,
      );
    }
    final List<String> segments = path.split(RegExp(r'[\\/]'));
    final List<String> meaningful = <String>[
      for (final String s in segments)
        if (s.isNotEmpty && s != '.') s,
    ];
    if (meaningful.isEmpty) {
      return const ArtifactJailVerdict.denied(ArtifactResolveFailure.emptyPath);
    }
    for (final String s in segments) {
      if (s == '..') {
        return const ArtifactJailVerdict.denied(
          ArtifactResolveFailure.escapesJail,
        );
      }
    }

    final String root = _normalize(jailRoot);
    final String target = _normalize(
      root.endsWith('/') ? '$root$path' : '$root/$path',
    );
    if (target == root) {
      return const ArtifactJailVerdict.denied(ArtifactResolveFailure.emptyPath);
    }
    if (!target.startsWith('$root/')) {
      return const ArtifactJailVerdict.denied(
        ArtifactResolveFailure.escapesJail,
      );
    }
    return ArtifactJailVerdict.allowed(target);
  }

  /// 读文件并算壳侧 sha256（§6.2.3）。**fail-closed**：任一步读不出返回 null。
  ///
  /// §6.1.2 末段：含 engine 步骤的提案，产物引用读不出来就不得进入确认。
  static Future<ArtifactRef?> resolve(
    String path, {
    required String jailRoot,
  }) async {
    return (await resolveDetailed(path, jailRoot: jailRoot)).ref;
  }

  /// 带失败分类的版本（预校验要把分类映射成稳定码，§6.1.2）。
  static Future<ArtifactResolveResult> resolveDetailed(
    String path, {
    required String jailRoot,
  }) async {
    final ArtifactJailVerdict verdict = check(path, jailRoot: jailRoot);
    final String? absolute = verdict.absolutePath;
    if (absolute == null) {
      return ArtifactResolveResult(
        ref: null,
        failure: verdict.failure ?? ArtifactResolveFailure.escapesJail,
      );
    }
    try {
      final File file = File(absolute);
      final List<int> bytes = await file.readAsBytes();
      // 读与判之间可能被换掉：再 stat 一次，确认读到的就是普通文件。
      final FileStat stat = await file.stat();
      if (stat.type != FileSystemEntityType.file) {
        return const ArtifactResolveResult(
          ref: null,
          failure: ArtifactResolveFailure.notAFile,
        );
      }
      return ArtifactResolveResult(
        ref: ArtifactRef(
          path: path,
          sha256Hex: sha256.convert(bytes).toString(),
        ),
        failure: null,
        byteSize: bytes.length,
      );
    } on PathNotFoundException {
      return const ArtifactResolveResult(
        ref: null,
        failure: ArtifactResolveFailure.missing,
      );
    } on FileSystemException {
      // 目录被当成文件读、权限不足、锁冲突等：一律归为不可读，不细分，
      // 因为细分只增加信息面，不改变「不得进入确认」这个结论。
      return const ArtifactResolveResult(
        ref: null,
        failure: ArtifactResolveFailure.unreadable,
      );
    } on FormatException {
      return const ArtifactResolveResult(
        ref: null,
        failure: ArtifactResolveFailure.unreadable,
      );
    }
  }

  /// 是否绝对路径。`/x`、`\x`（Windows 根相对）、`C:` / `C:\` / `C:/`、
  /// UNC `\\server` 都算。
  static bool _isAbsolute(String path) {
    if (path.isEmpty) return false;
    final int c0 = path.codeUnitAt(0);
    // '/' 与 '\\' 都算根：前者是 POSIX/UNC 形式，后者是 Windows 根相对。
    if (c0 == 0x2F || c0 == 0x5C) return true;
    if (path.length >= 2) {
      final int c1 = path.codeUnitAt(1);
      final bool isAsciiLetter =
          (c0 >= 0x41 && c0 <= 0x5A) || (c0 >= 0x61 && c0 <= 0x7A);
      // 'C:' 后跟分隔符才是盘符绝对路径：'a:b' 这种是相对路径（Dart 同义）。
      final bool colonSeparated = isAsciiLetter && c1 == 0x3A;
      if (colonSeparated && path.length == 2) return false;
      if (colonSeparated) {
        final int c2 = path.codeUnitAt(2);
        return c2 == 0x2F || c2 == 0x5C;
      }
    }
    return false;
  }

  static String _normalize(String p) {
    final StringBuffer out = StringBuffer();
    final List<String> parts = p.replaceAll('\\', '/').split('/');
    for (final String part in parts) {
      if (part.isEmpty || part == '.') continue;
      if (part == '..') {
        if (out.isNotEmpty) {
          out.write('/');
          out.write('..');
        } else {
          out.write('../');
        }
        continue;
      }
      if (out.isNotEmpty) out.write('/');
      out.write(part);
    }
    return out.toString();
  }
}

/// 一次带分类的解析结果。
class ArtifactResolveResult {
  const ArtifactResolveResult({
    required this.ref,
    required this.failure,
    this.byteSize,
  });

  /// 成功时的引用（含壳算的 sha256）。
  final ArtifactRef? ref;

  /// 失败分类；成功时为 null。
  final ArtifactResolveFailure? failure;

  /// 读到的字节数（失败时为 null）。`base64` 解码前后都用它做自检。
  final int? byteSize;

  bool get ok => ref != null;
}

/// sha256 的十六进制编码工具（与 `PayloadHash` 保持同一长度 64）。
abstract final class HexDigest {
  static String of(List<int> bytes) => sha256.convert(bytes).toString();

  static String ofUtf8(String text) => sha256.convert(utf8.encode(text)).toString();
}

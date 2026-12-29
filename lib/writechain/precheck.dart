import 'package:dshpartner/writechain/payload_hash.dart';
import 'package:dshpartner/writechain/artifact_ref.dart';

/// 预校验的稳定码（契约 `06` §6.1.2）。
///
/// **为什么是闭集**：预校验的结论要进确认卡与审计。若返回自由文本，
/// 「为什么不让确认」就变成每个调用点各写一份说明，用户看到的措辞会漂。
enum PrecheckCode {
  /// 通过。
  ok,

  /// 步骤为空——空提案不得进确认（否则确认卡上无内容可看）。
  emptySteps,

  /// 更新步缺基线版本。契约 `06:75`：所有写路径必须推进 version
  /// 或保存 before 快照，不得绕过版本/冲突检查。
  missingBaseVersion,

  /// 产物引用越界（不在 jail 内）。
  artifactOutsideJail,

  /// 产物引用指向的文件不存在（§6.1.2 v2 修订：读不出来就不得进入确认）。
  artifactMissing,

  /// 产物字节 hash 与声明不符——**确认的是 A、提交的是 B** 的那类事故。
  artifactHashMismatch,

  /// 产物存在但读不出（权限、锁、IO）。
  artifactUnreadable,
}

/// 预校验结果。
class PrecheckResult {
  const PrecheckResult.ok({
    this.resolvedArtifacts = const <ArtifactRef>[],
  }) : code = PrecheckCode.ok,
       detail = null,
       failedStepIndex = null;

  const PrecheckResult.rejected({
    required this.code,
    required this.detail,
    this.failedStepIndex,
  }) : resolvedArtifacts = const <ArtifactRef>[];

  final PrecheckCode code;

  /// 给模型看的稳定说明（不含用户正文、不含绝对路径）。
  final String? detail;

  /// 失败发生在第几步（便于模型只修那一步）。
  final int? failedStepIndex;

  /// 通过时**壳亲手读过并算过 hash** 的产物引用。
  ///
  /// 它们会被写进冻结 payload（§6.2.3：hash 由壳算，不采信引擎自报）。
  final List<ArtifactRef> resolvedArtifacts;

  bool get ok => code == PrecheckCode.ok;
}

/// 预校验本体（契约 `06` §6.1.2、§6.2.3）。
///
/// ## 它校验什么、不校验什么
///
/// **校验**（都在确认前，契约 §6.1.2 第一段「所有步骤在确认前完成
/// 类型注册、字段、枚举、格式、路径、版本和引用校验」）：
/// 1. 步骤非空；
/// 2. 更新步带 `baseVersion`；
/// 3. engine 步的产物引用**必须已存在且可读**，并由壳算 hash（§6.1.2 v2 修订）。
///
/// **不校验**：类型注册、字段合法性、日期可解析——那些在 `draft_ingest.dart`
/// 与各域 saver 里，本文件不重复实现（重复实现必然漂移）。
abstract final class Precheck {
  /// 跑一次预校验。
  ///
  /// [jailRoot] 是产物允许的根目录（工作区）。绝对路径与 `..` 一律拒。
  static Future<PrecheckResult> run({
    required List<FrozenStep> steps,
    required String jailRoot,
  }) async {
    if (steps.isEmpty) {
      return const PrecheckResult.rejected(
        code: PrecheckCode.emptySteps,
        detail: '提案没有步骤',
      );
    }

    final List<ArtifactRef> resolved = <ArtifactRef>[];

    for (int i = 0; i < steps.length; i++) {
      final FrozenStep step = steps[i];

      // ---- 版本检查：更新步必须带基线 ----
      //
      // `operation` 是自由字符串（`create` / `update` / `delete` / …），
      // 这里只认 `update` 前缀，其余步不强制基线（创建步本来就没有）。
      if (step.operation == 'update' && step.baseVersion == null) {
        return PrecheckResult.rejected(
          code: PrecheckCode.missingBaseVersion,
          detail: '更新步缺 baseVersion',
          failedStepIndex: i,
        );
      }

      // ---- 产物检查：engine 步必须有可读产物 ----
      //
      // **判据来源**：契约 `06:99`（v2 修订）——「当提案含 engine 步骤时，
      // 预校验多一步：产物引用必须已存在且可读。壳在冻结时读一次产物算
      // `contentHash`，读不出来就不得进入确认。」
      //
      // engine 步的判定是 `domain == 'engine'`（`FrozenStep.domain` 的闭集
      // 之一），不是靠 operation 猜。
      if (step.domain == 'engine') {
        final List<ArtifactRef> declared = step.refs;
        if (declared.isEmpty) {
          return PrecheckResult.rejected(
            code: PrecheckCode.artifactMissing,
            detail: 'engine 步骤没有产物引用',
            failedStepIndex: i,
          );
        }
        for (final ArtifactRef ref in declared) {
          final ArtifactResolveResult read = await ArtifactFiles.resolveDetailed(
            ref.path,
            jailRoot: jailRoot,
          );
          if (!read.ok) {
            return PrecheckResult.rejected(
              code: _codeFor(read.failure!),
              detail: '产物读不出来：${ref.path}',
              failedStepIndex: i,
            );
          }
          final ArtifactRef actual = read.ref!;
          // **hash 必须由壳自己算**（§6.2.3）。声明值与实读值不符即拒——
          // 那是「确认的是 A、提交的是 B」的唯一可查形态。
          if (ref.sha256Hex.isNotEmpty && ref.sha256Hex != actual.sha256Hex) {
            return PrecheckResult.rejected(
              code: PrecheckCode.artifactHashMismatch,
              detail: '产物 hash 与声明不符：${ref.path}',
              failedStepIndex: i,
            );
          }
          resolved.add(actual);
        }
      }
    }

    return PrecheckResult.ok(resolvedArtifacts: resolved);
  }

  static PrecheckCode _codeFor(ArtifactResolveFailure failure) =>
      switch (failure) {
        ArtifactResolveFailure.escapesJail ||
        ArtifactResolveFailure.absolutePath ||
        ArtifactResolveFailure.emptyPath => PrecheckCode.artifactOutsideJail,
        ArtifactResolveFailure.missing => PrecheckCode.artifactMissing,
        ArtifactResolveFailure.notAFile ||
        ArtifactResolveFailure.unreadable => PrecheckCode.artifactUnreadable,
      };
}

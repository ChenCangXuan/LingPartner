/// 清空记忆的执行体（W4 收轻：从指纹页上提到共用位置）。
///
/// 语义与收轻前的指纹页逐字等价：删 `person_relations` 行、按人格清掉
/// 伙伴域导入账本（命名空间 `dshpartner.partner`）、删 `personas/<personaKey>/`
/// 目录内容、再重建同一套九段骨架并复查。
///
/// **本执行体不弹窗**：二次确认与「先给范围」由调用页负责——
/// [ClearMemoryOutcome] 只有三种结局（清空 / 删不掉 / 目录没重建起来），
/// 没有「用户取消」这一档，把对话框放在这里就会逼出一个不诚实的返回值。
/// 调用页用 [describeClearScope] 取范围文案，自己 `AppConfirmDialog.show`
/// 二次确认后再调 [runClearMemory]。
///
/// [runClearMemory] 的 `table` 与 `context` 按契约签名保留（别的施工线按这个
/// 签名调用，不得改名改参数）；范围文案由 [describeClearScope] 算，执行体本身
/// 不读表、不碰 `BuildContext`。
library;

import 'dart:io';

import 'package:flutter/widgets.dart' show BuildContext;
import 'package:path/path.dart' as p;

import '../../../bundle/import_ledger.dart';
import '../../../core/partner/partner_copy.dart';
import '../../../data/db/db_names.dart';
import '../../../data/memory/memory_path_jail.dart';
import '../../../data/memory/person_table.dart';
import '../../../data/partner_data_layer.dart';

/// 清空记忆的三种结局。
enum ClearMemoryOutcome {
  /// 库行、账本与目录都删掉了，骨架也重建并复查通过。
  cleared,

  /// 删库行 / 删账本 / 删目录这一步就没过。
  deleteFailed,

  /// 删掉了，但九段骨架没重建回来（或复查不通过）。
  rebuildFailed,
}

/// 二次确认框里那句范围文案（逐字沿用收轻前的指纹页）。
///
/// 人物表条数读不到按 0 计、某一段数不到按 0 计——与原来一致：这一句只用来
/// 让用户看清「要删多少」，不承担判定。
Future<String> describeClearScope({
  required PartnerDataLayer layer,
  required PersonTable table,
  required String personaKey,
}) async {
  int personCount = 0;
  try {
    personCount = await table.countForPersona(personaKey);
  } catch (_) {
    personCount = 0;
  }
  final Map<MemoryArea, int> areaCounts = <MemoryArea, int>{};
  for (final MemoryArea area in MemoryArea.values) {
    if (!area.isDirectory) continue;
    int count = 0;
    try {
      count = (await layer.memoryStore.listArea(personaKey, area)).length;
    } catch (_) {
      count = 0;
    }
    areaCounts[area] = count;
  }
  int countOf(MemoryArea area) => areaCounts[area] ?? 0;
  final int total = areaCounts.values.fold<int>(
    0,
    (int sum, int value) => sum + value,
  );
  return '人物表里有 $personCount 条记录。\n'
      '心智目录里有 $total 条记忆条目：'
      '自我叙事 ${countOf(MemoryArea.selfNarrative)}、'
      '经历 ${countOf(MemoryArea.episodes)}、'
      '印象 ${countOf(MemoryArea.impressions)}、'
      '信念 ${countOf(MemoryArea.beliefs)}、'
      '工作上下文 ${countOf(MemoryArea.workContext)}、'
      '环境事实 ${countOf(MemoryArea.environmentFacts)}、'
      '行动经验 ${countOf(MemoryArea.actionExperience)}、'
      '画像 ${countOf(MemoryArea.portrait)}、'
      '日记 ${countOf(MemoryArea.journal)}。\n'
      '这会删掉${PartnerCopy.pronoun}的记忆、画像与日记。';
}

/// 清空执行体（调用页先自己弹二次确认）。
///
/// [rebuildSkeleton] 是重建骨架的注入缝：返回 false 即视为重建不可靠。
/// 既有用例靠它造「目录没重建起来」那一态；生产传 null，走默认重建。
Future<ClearMemoryOutcome> runClearMemory({
  required PartnerDataLayer layer,
  required PersonTable table,
  required String personaKey,
  required BuildContext context,
  Future<bool> Function()? rebuildSkeleton,
}) async {
  final Directory personaDir = Directory(
    p.join(layer.filesDir, PartnerPaths.personasDir, personaKey),
  );
  try {
    await layer.partnerDatabase.customStatement(
      'DELETE FROM person_relations WHERE persona_key = ?',
      <Object?>[personaKey],
    );
    // **心智对象的导入账本一起清**（裁定四）：对象被删而账本还在，
    // 下次导入同一份包时 `ImportLedger.classify` 判 duplicate 跳过写入，
    // 心智永远恢复不回来——用户看到的是「导入成功、记忆没了」。
    //
    // **只按命名空间精确删，不删整表**：同一张 `import_ledger_partner` 里
    // 还存着历史会话的账本（命名空间 `dshpartner.partner.session`），
    // 清空记忆不删会话，那些行必须留下。`import_ledger_task` /
    // `import_ledger_records` 也不动：清空记忆不删任务与记录，业务行还在
    // 库里，账本判 duplicate 跳过写入是正确的。
    //
    // **还要按人格收窄（D92）**：这张表里躺着**所有**人格的心智账本行，
    // 只按命名空间删等于「清一个人、把所有人的导入记录一起抹掉」。
    // 空串旧行一并清的理由见
    // `lib/bundle/import_ledger.dart::ImportLedger.deletePersonaNamespace`。
    await ImportLedger.forPartner(
      layer.partnerDatabase,
    ).deletePersonaNamespace(
      sourceNamespace: 'dshpartner.partner',
      personaKey: personaKey,
    );
    if (await personaDir.exists()) {
      await personaDir.delete(recursive: true);
    }
    final bool rebuilt = await _rebuildSkeleton(
      layer,
      personaKey,
      rebuildSkeleton,
    );
    final bool complete = await _skeletonComplete(personaDir);
    if (!rebuilt || !complete) return ClearMemoryOutcome.rebuildFailed;
  } catch (_) {
    // 删库行或删目录失败（裁定五：删不掉）。停在这里说明盘上状态没被清干净，
    // 再点一次只会重复同一个失败——调用页据此置灰入口。
    return ClearMemoryOutcome.deleteFailed;
  }
  return ClearMemoryOutcome.cleared;
}

/// 重建骨架：与 `bootstrapPartnerDataLayer` 同一套目录形状。
Future<bool> _rebuildSkeleton(
  PartnerDataLayer layer,
  String personaKey,
  Future<bool> Function()? injected,
) async {
  if (injected != null) {
    try {
      return await injected();
    } catch (_) {
      return false;
    }
  }
  try {
    final String root = p.join(
      layer.filesDir,
      PartnerPaths.personasDir,
      personaKey,
    );
    await Directory(root).create(recursive: true);
    for (final MemoryArea area in MemoryArea.values) {
      if (!area.isDirectory) continue;
      await Directory(p.join(root, area.segment)).create(recursive: true);
    }
    await Directory(p.join(root, 'journal', 'revisions')).create(recursive: true);
    return true;
  } catch (_) {
    return false;
  }
}

/// 复查：九个目录段与 `journal/revisions` 都在才算重建成功。
Future<bool> _skeletonComplete(Directory personaDir) async {
  try {
    if (!await personaDir.exists()) return false;
    for (final MemoryArea area in MemoryArea.values) {
      if (!area.isDirectory) continue;
      final Directory dir = Directory(p.join(personaDir.path, area.segment));
      if (!await dir.exists()) return false;
    }
    return await Directory(p.join(personaDir.path, 'journal', 'revisions'))
        .exists();
  } catch (_) {
    return false;
  }
}

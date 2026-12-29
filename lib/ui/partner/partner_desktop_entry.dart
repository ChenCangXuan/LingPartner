import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart' show Variable;
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/config/router_settings.dart';
import '../../core/partner/companion_profile.dart';
import '../../core/partner/persona_keys.dart';
import '../../data/db/tables.dart' show SessionHistoryOrigin;
import '../../data/memory/memory_path_jail.dart' show MemoryArea;
import '../../data/partner_data_layer.dart';
import '../../router/session_registry.dart' show PartnerSessionIds;

/// 只在手机内汇总类别。任何一项不确定时都交给本人决定，绝不把预览作为消息传走。
class PartnerDesktopEntry {
  const PartnerDesktopEntry({
    required this.dataLayer,
    required this.settings,
    required this.phoneState,
  });

  final PartnerDataLayer? Function() dataLayer;
  final RouterSettings Function() settings;
  final Set<String> Function() phoneState;

  Set<String> current(String persona, String session) {
    final registry = activeCompanionNotifier.value;
    return {
      if (session != PartnerSessionIds.mainConversationFor(persona)) '其他会话',
      if (registry.revision == 0 || registry.activePersonaKey != persona)
        '尚未核实的伙伴档案',
      if (persona != PartnerPersonaKeys.dafeiyu ||
          registry.profiles.entries.any(
            (e) =>
                !PartnerPersonaKeys.productionPersonas.contains(e.key) ||
                jsonEncode(e.value.toJson()) !=
                    jsonEncode(CompanionProfile.defaultFor(e.key).toJson()),
          ))
        '伙伴设置',
      ...phoneState(),
    };
  }

  Future<Set<String>> inspect(String persona, String session) async {
    final flags = current(persona, session);
    final layer = dataLayer();
    if (layer == null || !layer.personaKeys.contains(persona)) {
      return flags..add('尚未核实的手机资料');
    }
    final modelRevision = RouterSettings.changeRevision.value;
    final profile = activeCompanionNotifier.value;
    try {
      final prefs = await SharedPreferences.getInstance();
      if (CompanionProfileStore.hasStoredProfile(prefs)) flags.add('伙伴设置');
      if (prefs.containsKey(RouterSettings.kConfigKey) ||
          await settings().readConfig() != null) {
        flags.add('手机模型设置');
      }
      // 包括已归档、未登记到列表的旧历史和没有气泡的待答。只查存在性。
      final row = await layer.partnerDatabase
          .customSelect(
            '''
        SELECT EXISTS(SELECT 1 FROM session_history WHERE origin = ?)
            OR EXISTS(SELECT 1 FROM partner_sessions
                      WHERE id <> ? OR archived_at IS NOT NULL) AS history,
          EXISTS(SELECT 1 FROM worker_asks WHERE resolved_at IS NULL)
            OR EXISTS(SELECT 1 FROM plans WHERE settled_at IS NULL) AS pending,
          EXISTS(SELECT 1 FROM person_relations) AS relations
        ''',
            variables: [
              Variable.withString(SessionHistoryOrigin.partner),
              Variable.withString(
                PartnerSessionIds.mainConversationFor(persona),
              ),
            ],
          )
          .getSingle();
      if (row.read<int>('history') != 0) flags.add('历史对话');
      if (row.read<int>('pending') != 0) flags.add('待答或待确认事项');
      if (row.read<int>('relations') != 0 || await _hasMemory(layer)) {
        flags.add('人格或记忆');
      }
      if (layer != dataLayer() ||
          modelRevision != RouterSettings.changeRevision.value ||
          profile != activeCompanionNotifier.value) {
        flags.add('正在变更的手机资料');
      }
    } on Object {
      flags.add('尚未核实的手机资料');
    }
    return flags..addAll(current(persona, session));
  }

  static Future<bool> _hasMemory(PartnerDataLayer layer) async {
    final store = layer.memoryStore;
    Future<bool> nonEmpty(String path) async {
      if (await FileSystemEntity.type(path, followLinks: false) !=
          FileSystemEntityType.directory) {
        return true;
      }
      return !await Directory(path).list(followLinks: false).isEmpty;
    }

    if (!store.hasSharedUserRoot ||
        await nonEmpty(
          p.join(store.sharedUserRoot!, MemoryArea.portrait.segment),
        )) {
      return true;
    }
    // startup_stages_d 为全新安装也生成 SOUL、MEMORY、self_state 和 journal。
    // 检查可编辑或积累内容的目录，只判断非空，不读取正文或跟随链接。
    for (final key in layer.personaKeys) {
      if (!PartnerPersonaKeys.productionPersonas.contains(key) ||
          await FileSystemEntity.type(
                p.join(store.personasRoot, key),
                followLinks: false,
              ) !=
              FileSystemEntityType.directory) {
        return true;
      }
      for (final area in MemoryArea.values) {
        if (!area.isDirectory || area == MemoryArea.journal) continue;
        if (await nonEmpty(p.join(store.personasRoot, key, area.segment))) {
          return true;
        }
      }
    }
    return false;
  }
}

/// 设置页的信息架构（契约 `08` §8.8.2；1 个伙伴形象入口 + 3 个首页分组，自用 16 项、公开 15 项）。
///
/// `wire` 是稳定键：自动化键 `settingsEntry_<wire>` 由它拼出，改字即破自动化。
/// 旧 wire（`admission` / `skills` / `privacy` / `update`）不再使用；开发工具仅自用。
///
/// ## 关于类型形态
///
/// 这里用「带静态常量的类」而不是 `enum`：稳定键 [wire] 与静态常量供页面
/// 和测试直接引用，闭集由 [values] 唯一给出，不参与解析的旧 id 不再保留。
library;

import 'package:dshpartner/bootstrap/edition_ports.dart';
import 'package:flutter/widgets.dart';

import '../../core/theme/app_icons.dart';

/// 设置面的 16 个二级页（**闭集**，顺序即 hub 组内顺序；全项专图专用）。
final class SettingsPageId {
  const SettingsPageId._(this.wire, this.label, this.icon, this.colorSlot);

  static const SettingsPageId persona = SettingsPageId._(
    'persona',
    '形象与人格',
    AppIcons.partnerPersona,
    1,
  );
  static const SettingsPageId models = SettingsPageId._(
    'models',
    '大脑与模型',
    AppIcons.aiModel,
    1,
  );
  static const SettingsPageId memory = SettingsPageId._(
    'memory',
    '记忆与成长',
    AppIcons.partnerMemory,
    1,
  );
  static const SettingsPageId cadence = SettingsPageId._(
    'cadence',
    '沟通与协同',
    AppIcons.cadence,
    1,
  );
  static const SettingsPageId remoteAccount = SettingsPageId._(
    'remoteAccount',
    '服务器与账号',
    AppIcons.remoteAccount,
    3,
  );
  static const SettingsPageId remoteHosts = SettingsPageId._(
    'remoteHosts',
    '电脑与配对',
    AppIcons.remoteHost,
    3,
  );
  static const SettingsPageId hostKit = SettingsPageId._(
    'hostKit',
    '电脑端插件状态',
    AppIcons.hostKit,
    3,
  );
  static const SettingsPageId permissions = SettingsPageId._(
    'permissions',
    '系统权限总览',
    AppIcons.security,
    6,
  );
  static const SettingsPageId observation = SettingsPageId._(
    'observation',
    '屏幕观察与拦截',
    AppIcons.observation,
    6,
  );
  static const SettingsPageId mailAccounts = SettingsPageId._(
    'mailAccounts',
    '邮箱账号',
    AppIcons.mail,
    6,
  );
  static const SettingsPageId workspaces = SettingsPageId._(
    'workspaces',
    '电脑工作区与技能插件',
    AppIcons.folderTree,
    6,
  );
  static const SettingsPageId appearance = SettingsPageId._(
    'appearance',
    '应用外观',
    AppIcons.appearance,
    9,
  );
  static const SettingsPageId notifications = SettingsPageId._(
    'notifications',
    '通知与提醒',
    AppIcons.bellRing,
    9,
  );
  static const SettingsPageId storage = SettingsPageId._(
    'storage',
    '数据、存储与隐私',
    AppIcons.storage,
    9,
  );
  static const SettingsPageId diagnostics = SettingsPageId._(
    'diagnostics',
    '日志与更新',
    AppIcons.diagnostics,
    9,
  );
  static const SettingsPageId devTools = SettingsPageId._(
    'devTools',
    '开发工具',
    AppIcons.devTools,
    9,
  );

  /// 首页阅读顺序。伙伴形象仍是形象与人格的同一个入口，排在最前。
  static List<SettingsPageId> get values => <SettingsPageId>[
    persona,
    for (final SettingsGroup group in SettingsGroup.values) ...group.pages,
  ];

  /// 稳定键（自动化、持久化用）。
  final String wire;

  /// 界面标题。
  final String label;

  /// 入口图标。
  final IconData icon;

  /// 二级页的语义色档。首页重新分组不改变这些页面的颜色。
  final int colorSlot;

  static SettingsPageId? tryParse(String? value) {
    for (final SettingsPageId id in values) {
      if (id.wire == value) return id;
    }
    return null;
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) || (other is SettingsPageId && other.wire == wire);

  @override
  int get hashCode => wire.hashCode;

  @override
  String toString() => 'SettingsPageId.$wire';
}

/// 设置首页的三组阅读顺序；伙伴头像与其它入口同列，不再单列封面。
enum SettingsGroup {
  myPartner('伙伴', <SettingsPageId>[
    SettingsPageId.models,
    SettingsPageId.memory,
    SettingsPageId.cadence,
  ]),
  computerConnection('设备与协作', <SettingsPageId>[SettingsPageId.remoteHosts]),
  appAndSystem('本机与偏好', <SettingsPageId>[
    SettingsPageId.appearance,
    SettingsPageId.notifications,
    SettingsPageId.permissions,
    SettingsPageId.observation,
    SettingsPageId.mailAccounts,
    SettingsPageId.storage,
    SettingsPageId.diagnostics,
    SettingsPageId.devTools,
  ]);

  const SettingsGroup(this.label, this._pages);

  final String label;
  final List<SettingsPageId> _pages;
  List<SettingsPageId> get pages => EditionPorts.personal
      ? _pages
      : _pages
            .where((id) => id != SettingsPageId.devTools)
            .toList(growable: false);
}

/// 每个二级页的一句话说明（hub 上的副标题）。
abstract final class SettingsPageBlurb {
  static String of(SettingsPageId id) => switch (id) {
    SettingsPageId.persona => '形象、角色包与尺寸',
    SettingsPageId.models => '管理模型供应商与本机用量',
    SettingsPageId.memory => '人物、记忆整理与备份入口',
    SettingsPageId.cadence => '进展汇报和催办节奏',
    SettingsPageId.remoteAccount => '连接服务、登录和配对',
    SettingsPageId.remoteHosts => '扫码连接，管理同网和外出连接',
    SettingsPageId.hostKit => '插件复检与安装指引',
    SettingsPageId.permissions => '四项授权与信任模式',
    SettingsPageId.observation => '屏幕观察、排除应用与识图',
    SettingsPageId.mailAccounts => '账号与发信确认',
    SettingsPageId.workspaces => '管理目录和可用技能',
    SettingsPageId.appearance => '深浅色与调色板',
    SettingsPageId.notifications => '任务提醒与免打扰',
    SettingsPageId.storage => '导入导出、留存与隐私',
    SettingsPageId.diagnostics => '诊断信息与版本检查',
    SettingsPageId.devTools => '测试数据、模型通道与调试项',
    _ => '',
  };
}

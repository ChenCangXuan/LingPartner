/// 手机 Worker 的工具族闭集（契约 `06` §6.3：13 个族 / 44 个工具）。
///
/// 本批新增的 `log` 族已同步进契约 `06` §6.3.12a 与 `scripts/check_tool_registry.py`。
///
/// ## 为什么族号不是 `T*`
///
/// `T1`–`T14` 是 **Router** 的族号空间（`06` §6.2.1，14 个族号、在用 13 族）。
/// 手机 Worker 的 13 族是另一套面：两者的工具名、参数、载体都不同，共用族号会
/// 让「这一族的第 3 个工具」在两处指不同的东西。所以本文件用语义 id
/// （`sms` / `notification` …），它们同时是门禁脚本与工具清单的分组键。
///
/// ## 为什么族 id 是下划线而不是中文
///
/// 它进稳定码与测试断言（`missing_family:sms`），必须是可 grep 的 ASCII。
/// 中文名只作 `label`，给人看。
library;

import 'package:dshpartner/bootstrap/edition_ports.dart';

import 'phone_carrier.dart' show PhoneCapabilities;

/// 手机 Worker 的工具族（闭集 13）。
abstract final class PhoneToolFamilies {
  static const String sms = 'sms';
  static const String notification = 'notification';
  static const String notificationRule = 'notification_rule';
  static const String gallery = 'gallery';
  static const String file = 'file';
  static const String material = 'material';
  static const String screen = 'screen';
  static const String appBehavior = 'app_behavior';
  static const String mail = 'mail';
  static const String compute = 'compute';
  static const String time = 'time';
  static const String appConfig = 'app_config';
  static const String log = 'log';

  /// 全部族 id（顺序即注册表装配顺序，也即模型看到的工具顺序）。
  static List<String> get all => <String>[
    sms,
    notification,
    notificationRule,
    gallery,
    file,
    material,
    screen,
    appBehavior,
    mail,
    compute,
    time,
    appConfig,
    if (EditionPorts.personal) log,
  ];

  /// 中文名（只给人看，不进门禁断言）。
  static Map<String, String> get labels => <String, String>{
    sms: '短信',
    notification: '通知',
    notificationRule: '通知拦截',
    gallery: '相册',
    file: '文件',
    material: '资料与笔记',
    screen: '屏幕',
    appBehavior: 'App 行为',
    mail: '邮箱',
    compute: '计算',
    time: '时间',
    appConfig: '软件配置',
    if (EditionPorts.personal) log: '日志',
  };

  static bool isKnown(String family) => all.contains(family);

  /// 只依赖纯 Dart 计算/本机业务、不冒充手机物理能力的族。
  ///
  /// 桌面端可以执行这些工具；其余族依赖手机硬件/系统授权，
  /// 桌面执行时必须如实返回 `capability_unavailable`。
  static const Set<String> desktopCapableFamilies = <String>{
    compute,
    time,
    material,
    log,
  };

  static bool requiresPhoneDevice(String family) =>
      !desktopCapableFamilies.contains(family);

  /// 族依赖的原生能力名（无专属能力时返回 null）。
  static String? capabilityOf(String family) => switch (family) {
    sms => PhoneCapabilities.sms,
    notification => PhoneCapabilities.notificationAccess,
    notificationRule => PhoneCapabilities.notificationAccess,
    gallery => PhoneCapabilities.media,
    file => PhoneCapabilities.saf,
    screen => PhoneCapabilities.accessibility,
    appBehavior => PhoneCapabilities.usageStats,
    mail => PhoneCapabilities.mail,
    _ => null,
  };

  /// 每族的工具数（`06` §6.3.1 的逐项相加：3+3+5+3+3+2+5+4+8+1+4+2+1 = 44）。
  static Map<String, int> get counts => <String, int>{
    sms: 3,
    notification: 3,
    notificationRule: 5,
    gallery: 3,
    file: 3,
    material: 2,
    screen: 5,
    appBehavior: 4,
    mail: 8,
    compute: 1,
    time: 4,
    appConfig: 2,
    if (EditionPorts.personal) log: 1,
  };
}

/// 44 个工具名（闭集，逐项等于 `06` §6.3.2–§6.3.14 的参数表）。
///
/// **顺序 = 模型看到的顺序 = 门禁断言的顺序**。改这里的任何一行都属于契约变更。
abstract final class PhoneToolNames {
  // 短信（3）
  static const String smsList = 'sms_list';
  static const String smsSearch = 'sms_search';
  static const String smsReadThread = 'sms_read_thread';

  // 通知（3）
  static const String notificationList = 'notification_list';
  static const String notificationApps = 'notification_apps';
  static const String notificationStats = 'notification_stats';

  // 通知拦截与事件触发器（5）
  static const String notificationRuleCreate = 'notification_rule_create';
  static const String ruleList = 'rule_list';
  static const String ruleTest = 'rule_test';
  static const String ruleDelete = 'rule_delete';
  static const String automationRule = 'automation_rule';

  // 相册（3）
  static const String galleryList = 'gallery_list';
  static const String galleryRead = 'gallery_read';
  static const String gallerySearch = 'gallery_search';

  // 文件（3）
  static const String fileList = 'file_list';
  static const String fileRead = 'file_read';
  static const String fileSearch = 'file_search';

  // 资料与笔记（2）
  static const String materialSave = 'material_save';
  static const String noteAttachMaterial = 'note_attach_material';

  // 屏幕（5）
  static const String screenRead = 'screen_read';
  static const String screenTap = 'screen_tap';
  static const String screenScroll = 'screen_scroll';
  static const String screenKey = 'screen_key';
  static const String handoff = 'handoff';

  // App 行为与受控操控（4）
  static const String appUsageStats = 'app_usage_stats';
  static const String appForegroundStats = 'app_foreground_stats';
  static const String appOpen = 'app_open';
  static const String androidShell = 'android_shell';

  // 邮箱（8）
  static const String mailFolders = 'mail_folders';
  static const String mailList = 'mail_list';
  static const String mailRead = 'mail_read';
  static const String mailSearch = 'mail_search';
  static const String mailAttachmentRead = 'mail_attachment_read';
  static const String mailSend = 'mail_send';
  static const String mailReply = 'mail_reply';
  static const String mailForward = 'mail_forward';

  // 计算（1）
  static const String compute = 'compute';

  // 时间（4）
  static const String timeDateAdd = 'time_date_add';
  static const String timeDateDiff = 'time_date_diff';
  static const String timeZoneConvert = 'time_zone_convert';
  static const String timeLogicalDay = 'time_logical_day';

  // 软件配置（2）
  static const String appConfigRead = 'app_config_read';
  static const String appConfigWrite = 'app_config_write';

  // 日志（1）
  static const String logUpload = 'log_upload';

  /// 全部 44 个名字（按族序）。
  static List<String> get all => <String>[
    smsList,
    smsSearch,
    smsReadThread,
    notificationList,
    notificationApps,
    notificationStats,
    notificationRuleCreate,
    ruleList,
    ruleTest,
    ruleDelete,
    automationRule,
    galleryList,
    galleryRead,
    gallerySearch,
    fileList,
    fileRead,
    fileSearch,
    materialSave,
    noteAttachMaterial,
    screenRead,
    screenTap,
    screenScroll,
    screenKey,
    handoff,
    appUsageStats,
    appForegroundStats,
    appOpen,
    androidShell,
    mailFolders,
    mailList,
    mailRead,
    mailSearch,
    mailAttachmentRead,
    mailSend,
    mailReply,
    mailForward,
    compute,
    timeDateAdd,
    timeDateDiff,
    timeZoneConvert,
    timeLogicalDay,
    appConfigRead,
    appConfigWrite,
    if (EditionPorts.personal) logUpload,
  ];

  /// 族 → 工具名（门禁脚本逐族比对用）。
  static Map<String, List<String>> get byFamily => <String, List<String>>{
    PhoneToolFamilies.sms: <String>[smsList, smsSearch, smsReadThread],
    PhoneToolFamilies.notification: <String>[
      notificationList,
      notificationApps,
      notificationStats,
    ],
    PhoneToolFamilies.notificationRule: <String>[
      notificationRuleCreate,
      ruleList,
      ruleTest,
      ruleDelete,
      automationRule,
    ],
    PhoneToolFamilies.gallery: <String>[
      galleryList,
      galleryRead,
      gallerySearch,
    ],
    PhoneToolFamilies.file: <String>[fileList, fileRead, fileSearch],
    PhoneToolFamilies.material: <String>[materialSave, noteAttachMaterial],
    PhoneToolFamilies.screen: <String>[
      screenRead,
      screenTap,
      screenScroll,
      screenKey,
      handoff,
    ],
    PhoneToolFamilies.appBehavior: <String>[
      appUsageStats,
      appForegroundStats,
      appOpen,
      androidShell,
    ],
    PhoneToolFamilies.mail: <String>[
      mailFolders,
      mailList,
      mailRead,
      mailSearch,
      mailAttachmentRead,
      mailSend,
      mailReply,
      mailForward,
    ],
    PhoneToolFamilies.compute: <String>[compute],
    PhoneToolFamilies.time: <String>[
      timeDateAdd,
      timeDateDiff,
      timeZoneConvert,
      timeLogicalDay,
    ],
    PhoneToolFamilies.appConfig: <String>[appConfigRead, appConfigWrite],
    if (EditionPorts.personal) PhoneToolFamilies.log: <String>[logUpload],
  };
}

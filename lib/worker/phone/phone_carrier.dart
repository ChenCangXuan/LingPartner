/// 手机原生载体的 Dart 侧接缝（契约 `06` §6.3.1 的载体表）。
///
/// ## 为什么是一层端口，而不是工具直接调 MethodChannel
///
/// 载体表里的七个原生类（`SmsReader` / `NotificationListener` / `MediaReader` /
/// `SafReader` / `A11yDriver` / `UsageStatsReader` / `MailClient`）里有六个在
/// Kotlin 侧，一个（邮箱）在 Dart 侧。工具层不该知道这个区别：它只该知道
/// 「这个能力能不能用、用不了是什么稳定码」。
///
/// 于是本文件给出一个 [PhoneCarrier]：**每个方法对应一次原生往返**，
/// 返回 [CarrierResult]（成功带 payload、失败带稳定码）。Kotlin 侧一个通道实现它，
/// 测试侧一个内存实现它，工具层两边都不认识。
///
/// ## 三条纪律
///
/// 1. **失败不抛异常**。载体缺失、权限被撤、系统解绑都是**可预期状态**，
///    以稳定码回给模型（`06` §6.3.1 的传播语义表）。抛异常会把
///    「权限没开」变成 `tool_error:<Type>`，模型看不懂。
/// 2. **稳定码只有三个来源**：`carrier_missing:<tool>`、`permission_revoked:<capability>`、
///    `capability_lost:<capability>`。其余（`bad_argument` 等）由工具层自己判。
/// 3. **不带用户正文进日志**：本层只回码与结构化 payload（`09` 证据纪律）。
library;

/// 载体调用的结果。
///
/// 用 sealed class 而不是 `(Map?, String?)` 元组：后者允许「既成功又失败」
/// 这种不存在的状态，读代码的人每次都要自己排除它。
sealed class CarrierResult {
  const CarrierResult();
}

/// 成功。
class CarrierOk extends CarrierResult {
  const CarrierOk(this.payload);

  final Map<String, Object?> payload;
}

/// 失败：只带稳定码与一句可执行说明。
class CarrierFailure extends CarrierResult {
  const CarrierFailure(this.code, {this.hint});

  /// 稳定码（`carrier_missing:*` / `permission_revoked:*` / `capability_lost:*` /
  /// `screen_stale` / `not_found` / `bad_argument` / `timeout`）。
  final String code;

  /// 给模型看的可执行说明（「该功能要求权限 X，请到设置页开启」这类）。
  ///
  /// **不是给用户的文案**：Worker 不直接对用户说话（`02` §2.1.3 禁令二）。
  final String? hint;
}

/// 手机原生能力的接缝。
///
/// 所有方法都是「一次往返」：不做连接复用、不做后台轮询
/// （与 `06` §6.3.9 的 M5 同一纪律：每次调用建连、用完即断）。
abstract class PhoneCarrier {
  /// 能力是否可用。不可用时返回 null；可用返回 null 表示「无需说明」。
  ///
  /// [capability] 取值见 [PhoneCapabilities]。
  Future<CarrierResult> capability(String capability);

  // ---- 短信（`06` §6.3.2）----

  Future<CarrierResult> smsList({
    required int limit,
    String? cursor,
    String? since,
  });

  Future<CarrierResult> smsSearch({
    required String query,
    String? sender,
    String? since,
    String? until,
    required int limit,
  });

  Future<CarrierResult> smsReadThread({
    required String threadId,
    required int maxMessages,
  });

  // ---- 通知（`06` §6.3.3）----

  Future<CarrierResult> notificationList({
    required int limit,
    String? cursor,
    String? since,
    String? app,
  });

  Future<CarrierResult> notificationApps({
    String? since,
    required bool includeStats,
  });

  Future<CarrierResult> notificationStats({
    required String from,
    required String to,
    required String groupBy,
  });

  /// 撤回一条通知（拦截规则命中 `drop` 时用，`06` §6.3.4）。
  Future<CarrierResult> notificationCancel(String notificationKey);

  // ---- 相册（`06` §6.3.5）----

  Future<CarrierResult> galleryList({
    required int limit,
    String? cursor,
    String? from,
    String? to,
  });

  Future<CarrierResult> galleryRead({
    required String mediaId,
    required bool includeOcr,
    required int maxTextChars,
  });

  Future<CarrierResult> gallerySearch({
    required String query,
    String? album,
    String? from,
    String? to,
    required int limit,
  });

  // ---- 文件（`06` §6.3.6）----

  Future<CarrierResult> fileList({
    required String root,
    String? cursor,
    required int limit,
    List<String>? extensions,
  });

  Future<CarrierResult> fileRead({
    required String fileId,
    required int maxChars,
    required String encoding,
  });

  /// 读原始字节（邮件附件用；[fileRead] 只解文本，二进制读不了）。
  Future<CarrierResult> fileBytes({
    required String fileId,
    required int maxBytes,
  });

  Future<CarrierResult> fileSearch({
    required String query,
    String? root,
    required bool contentSearch,
    required int limit,
  });

  /// 已授权的 SAF 目录树清单（`file_list` 的 `safTree` root 靠它）。
  Future<CarrierResult> safTrees();

  /// 打开系统目录选择器，让用户选一棵树并持久化授权。
  ///
  /// **必须由用户操作触发**（`ACTION_OPEN_DOCUMENT_TREE` 不能静默调起），
  /// 所以它不是工具，是设置页的动作；工具层只读 [safTrees] 的结果。
  Future<CarrierResult> pickSafTree();

  /// 撤销一棵已授权目录树（D91）：系统持久授权与本机记账两边都撤。
  ///
  /// 与 [pickSafTree] 同一类动作，不是工具：撤销是用户的一次决定，不交给模型代做。
  /// 撤销后 [safTrees] 少这一棵；若这是最后一棵，「文件」能力随之变回未开启。
  Future<CarrierResult> forgetSafTree({required String treeId});

  // ---- 屏幕（`06` §6.3.7）----

  Future<CarrierResult> screenRead({
    required String detail,
    required bool includeImage,
    required bool background,
    required int maxPages,
  });

  Future<CarrierResult> screenTap({
    required String screenId,
    String? elementId,
    int? x,
    int? y,
    String? text,
    required bool long,
    required String action,
    int? x2,
    int? y2,
    bool background = false,
    int? displayId,
  });

  Future<CarrierResult> screenScroll({
    required String screenId,
    required String direction,
    required int distance,
    String? elementId,
    bool background = false,
    int? displayId,
  });

  Future<CarrierResult> screenKey({
    required String screenId,
    required String key,
    List<String>? modifiers,
    bool background = false,
    int? displayId,
  });

  /// 把手机交还用户，等「继续 / 停止」，最长 [timeoutMinutes] 分钟。
  Future<CarrierResult> handoff({
    required String reason,
    required String action,
    required int timeoutMinutes,
  });

  // ---- App 行为（`06` §6.3.8）----

  Future<CarrierResult> appUsageStats({
    required String from,
    required String to,
    String? app,
    required String granularity,
    required int limit,
  });

  Future<CarrierResult> appForegroundStats({
    required String from,
    required String to,
    required bool includeSessions,
    required int limit,
  });

  Future<CarrierResult> appOpen({
    required String packageName,
    String? activity,
    required bool background,
  });

  Future<CarrierResult> androidShell({
    required String command,
    required int timeoutMs,
  });
}

/// 能力名（稳定串，进稳定码）。
abstract final class PhoneCapabilities {
  static const String sms = 'sms';
  static const String notificationAccess = 'notification_access';
  static const String media = 'media';
  static const String saf = 'saf';
  static const String accessibility = 'accessibility';
  static const String usageStats = 'usage_stats';
  static const String mail = 'mail';

  static const List<String> all = <String>[
    sms,
    notificationAccess,
    media,
    saf,
    accessibility,
    usageStats,
    mail,
  ];
}

/// 能力值 → 一句用途文案（`08` §8.6.1 权限页与 §8.8.2 账号页共用）。
///
/// **只做映射，不含状态**：能不能用由 `PermissionChannel.capability` 判、
/// 授权后有没有生效由载体判。两件事合在一起，页面就会把「没授权」
/// 说成「不支持」——那是两种不同的下一步（去授权 / 换机型）。
abstract final class PhoneCapabilityLabel {
  static const String sms = '收发短信，读取验证码';
  static const String media = '读取相册里的照片与视频';
  static const String saf = '读写你授权过的文件夹';
  static const String notificationAccess = '读取通知栏里的消息';
  static const String accessibility = '代你点击和滑动屏幕';
  static const String usageStats = '统计各 App 的使用时长';
  static const String mail = '用你的邮箱收发信';

  /// 未知能力返回空串：调用方见空串就知道「没有现成人话」，
  /// 不会把 `usage_stats` 这类稳定串直接甩到用户眼前。
  static String of(String capability) => switch (capability) {
    PhoneCapabilities.sms => sms,
    PhoneCapabilities.media => media,
    PhoneCapabilities.saf => saf,
    PhoneCapabilities.notificationAccess => notificationAccess,
    PhoneCapabilities.accessibility => accessibility,
    PhoneCapabilities.usageStats => usageStats,
    PhoneCapabilities.mail => mail,
    _ => '',
  };
}

/// 载体缺席时的实现：**每个方法都回 `carrier_missing:<tool>`**。
///
/// 为什么不是「返回空集合」：空集合是假成功——模型会把它当成「手机上没有短信」，
/// 汇报给用户。稳定码让它知道这条能力还没接上（与 `no_port:T1` 同一条纪律，
/// `06` §6.6.2）。
class AbsentPhoneCarrier implements PhoneCarrier {
  const AbsentPhoneCarrier();

  CarrierResult _missing(String tool) =>
      CarrierFailure('carrier_missing:$tool');

  @override
  Future<CarrierResult> capability(String capability) async =>
      CarrierFailure('carrier_missing:$capability');

  @override
  Future<CarrierResult> smsList({
    required int limit,
    String? cursor,
    String? since,
  }) async => _missing('sms_list');

  @override
  Future<CarrierResult> smsSearch({
    required String query,
    String? sender,
    String? since,
    String? until,
    required int limit,
  }) async => _missing('sms_search');

  @override
  Future<CarrierResult> smsReadThread({
    required String threadId,
    required int maxMessages,
  }) async => _missing('sms_read_thread');

  @override
  Future<CarrierResult> notificationList({
    required int limit,
    String? cursor,
    String? since,
    String? app,
  }) async => _missing('notification_list');

  @override
  Future<CarrierResult> notificationApps({
    String? since,
    required bool includeStats,
  }) async => _missing('notification_apps');

  @override
  Future<CarrierResult> notificationStats({
    required String from,
    required String to,
    required String groupBy,
  }) async => _missing('notification_stats');

  @override
  Future<CarrierResult> notificationCancel(String notificationKey) async =>
      _missing('notification_cancel');

  @override
  Future<CarrierResult> galleryList({
    required int limit,
    String? cursor,
    String? from,
    String? to,
  }) async => _missing('gallery_list');

  @override
  Future<CarrierResult> galleryRead({
    required String mediaId,
    required bool includeOcr,
    required int maxTextChars,
  }) async => _missing('gallery_read');

  @override
  Future<CarrierResult> gallerySearch({
    required String query,
    String? album,
    String? from,
    String? to,
    required int limit,
  }) async => _missing('gallery_search');

  @override
  Future<CarrierResult> fileList({
    required String root,
    String? cursor,
    required int limit,
    List<String>? extensions,
  }) async => _missing('file_list');

  @override
  Future<CarrierResult> fileRead({
    required String fileId,
    required int maxChars,
    required String encoding,
  }) async => _missing('file_read');

  @override
  Future<CarrierResult> fileBytes({
    required String fileId,
    required int maxBytes,
  }) async => _missing('file_read');

  @override
  Future<CarrierResult> fileSearch({
    required String query,
    String? root,
    required bool contentSearch,
    required int limit,
  }) async => _missing('file_search');

  @override
  Future<CarrierResult> safTrees() async => _missing('file_list');

  @override
  Future<CarrierResult> pickSafTree() async => _missing('file_list');

  @override
  Future<CarrierResult> forgetSafTree({required String treeId}) async =>
      _missing('file_list');

  @override
  Future<CarrierResult> screenRead({
    required String detail,
    required bool includeImage,
    required bool background,
    required int maxPages,
  }) async => _missing('screen_read');

  @override
  Future<CarrierResult> screenTap({
    required String screenId,
    String? elementId,
    int? x,
    int? y,
    String? text,
    required bool long,
    required String action,
    int? x2,
    int? y2,
    bool background = false,
    int? displayId,
  }) async => _missing('screen_tap');

  @override
  Future<CarrierResult> screenScroll({
    required String screenId,
    required String direction,
    required int distance,
    String? elementId,
    bool background = false,
    int? displayId,
  }) async => _missing('screen_scroll');

  @override
  Future<CarrierResult> screenKey({
    required String screenId,
    required String key,
    List<String>? modifiers,
    bool background = false,
    int? displayId,
  }) async => _missing('screen_key');

  @override
  Future<CarrierResult> handoff({
    required String reason,
    required String action,
    required int timeoutMinutes,
  }) async => _missing('handoff');

  @override
  Future<CarrierResult> appUsageStats({
    required String from,
    required String to,
    String? app,
    required String granularity,
    required int limit,
  }) async => _missing('app_usage_stats');

  @override
  Future<CarrierResult> appForegroundStats({
    required String from,
    required String to,
    required bool includeSessions,
    required int limit,
  }) async => _missing('app_foreground_stats');

  @override
  Future<CarrierResult> appOpen({
    required String packageName,
    String? activity,
    required bool background,
  }) async => _missing('app_open');

  @override
  Future<CarrierResult> androidShell({
    required String command,
    required int timeoutMs,
  }) async => _missing('android_shell');
}

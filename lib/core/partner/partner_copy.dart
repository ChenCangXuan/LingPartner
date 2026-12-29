import 'persona_keys.dart';

/// 用户可见的伙伴文案（契约 §7.1/§V11）。
///
/// 「App 席位、设置、提醒、空态、错误提示与 ch01–ch07 手册的默认伙伴文案为
/// 大肥鱼；墨理只出现在测试/切换路径，用户可见字符串不再以墨理作为默认
/// 助手名。」
///
/// 为什么是**静态可变**而不是 provider：这些字符串散布在 toast、错误文案、
/// 空态、原生桥接文案里，很多位置拿不到 `WidgetRef`（例如工具执行失败、
/// 后台回调）。静态值在启动时由 [PartnerRuntime] 从活跃 persona 写入一次，
/// 是全应用唯一的名字真源；provider 版本只服务于需要重建的 widget。
///
/// 名字本身仍以 persona 目录为准：`PartnerPersonaKeys.displayNameOf`。
class PartnerCopy {
  PartnerCopy._();

  /// 当前伙伴显示名（启动时由 [CompanionProfile] 或 persona 目录写入，缺省为生产默认）。
  static String _name = PartnerPersonaKeys.dafeiyuDisplayName;

  /// 当前伙伴人称代词（如 `她`/`他`/`它`）。
  static String _pronoun = '她';

  /// 读取当前名字。
  static String get name => _name;

  /// 读取当前人称代词。
  static String get pronoun => _pronoun;

  /// 由运行时在 persona 初始化或换装改名后写入（优先使用用户自定义展示名与代词）。
  static void applyProfile({
    required String displayName,
    String? pronoun,
  }) {
    final String trimmedName = displayName.trim();
    if (trimmedName.isNotEmpty) {
      _name = trimmedName;
    }
    final String trimmedPronoun = (pronoun ?? '').trim();
    if (trimmedPronoun.isNotEmpty) {
      _pronoun = trimmedPronoun;
    }
  }

  /// 由运行时在 persona 初始化后写入。
  ///
  /// 只接受非空值；空值忽略（宁可用旧名字，也不显示空字符串）。
  static void setName(String personaKey) {
    final resolved = PartnerPersonaKeys.displayNameOf(
      PartnerPersonaKeys.resolve(personaKey),
    );
    if (resolved.trim().isEmpty) return;
    _name = resolved;
  }

  /// 测试与诊断用：恢复生产默认。
  static void resetForTest() {
    _name = PartnerPersonaKeys.dafeiyuDisplayName;
    _pronoun = '她';
  }
}

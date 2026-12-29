import 'package:flutter/foundation.dart';

/// 伙伴人格标识与默认身份（契约 `03` §3.9.2）。
///
/// **大肥鱼（`dafeiyu`）是唯一生产默认 persona**；墨理（`moli`）只是切换链路与
/// 记忆隔离的测试角色，只由 kDebugMode 的 DevPack/测试夹具注册与激活，
/// release 不含该行、不含切向它的生产入口。
///
/// personaKey 是稳定契约：显示名可以改，key 不改（历史会话、记忆、pack 绑定
/// 都按 key 归属）。
///
/// **`dafeiyu` 而不是 `dahuyu`**：旧契约把"大肥鱼"的拼音写成 `dahuyu`，
/// 契约 `03` §3.9.2 已明文更正为 `dafeiyu`（正确拼音）。本工程从零起步、
/// 无历史数据迁移负担，因此从第一天就用正确拼写。
class PartnerPersonaKeys {
  PartnerPersonaKeys._();

  /// 唯一生产默认 persona（与极其猫共同构成内置独立伙伴双选）。
  static const dafeiyu = 'dafeiyu';

  /// 第二位内置独立生产 persona：极其猫。
  static const jiqimao = 'jiqimao';

  /// 测试 persona。**不是生产可选角色**，见 [debugOnlyPersonas]。
  static const moli = 'moli';

  /// 生产默认 persona 的显示名。
  static const dafeiyuDisplayName = '大肥鱼';

  /// 极其猫的显示名。
  static const jiqimaoDisplayName = '极其猫';

  /// moli 的显示名（仅测试路径可见）。
  static const moliDisplayName = '墨理';

  /// 生产可注册的 persona key 集合。
  static const productionPersonas = {dafeiyu, jiqimao};

  /// 仅 kDebugMode 可注册/激活的 persona。
  static const debugOnlyPersonas = {moli};

  /// 该 key 在当前构建下是否允许注册/激活。
  static bool isAvailable(String personaKey) {
    if (productionPersonas.contains(personaKey)) return true;
    if (debugOnlyPersonas.contains(personaKey)) return kDebugMode;
    // 生产环境不禁止用户自建 persona 的**数据**（记忆按 key 隔离），
    // 但默认与内置资产只认上面两个；未知 key 由调用方按缺省解析处理。
    return true;
  }

  /// 解析实际采用的 persona key。
  ///
  /// 规则只有两条：空 → 生产默认；**当前构建不可用** → 生产默认。可用性由
  /// [isAvailable] 判定（moli 只在 kDebugMode 可用）。除这两条外一律原样返回，
  /// 包括用户自建 persona —— 记忆与会话按 key 隔离，强行归一会串档。
  static String resolve(String? personaKey) {
    if (personaKey == null || personaKey.trim().isEmpty) return dafeiyu;
    final key = personaKey.trim();
    if (!isAvailable(key)) return dafeiyu;
    return key;
  }

  /// 显示名（未知 key 回落到 key 本身，不编造名字）。
  static String displayNameOf(String personaKey) => switch (personaKey) {
    dafeiyu => dafeiyuDisplayName,
    jiqimao => jiqimaoDisplayName,
    moli => moliDisplayName,
    _ => personaKey,
  };

  /// persona 提示词在 PromptRegistry 里的 module key（契约 `03` §3.9.3）。
  ///
  /// 开发真源是 `assets/prompts_src/partner/persona/<personaKey>.yaml`，
  /// YAML 的 `module` 为 `partner/persona/<personaKey>`、
  /// `prompt_type` 为 `system_prompt`。
  static String promptModuleOf(String personaKey) =>
      'partner/persona/$personaKey';

  /// 提示词类型常量。
  static const promptType = 'system_prompt';

  /// 外观和人格分别选择。已保存的旧资源标识只用于识别存量偏好。
  static const defaultPackId = 'gemini';
  static const retiredPackId = 'dafeiyu-core';

  /// 测试占位 pack（只供服务/解析/自动化测试，不得作为生产默认）。
  static const placeholderPackId = 'placeholder-test';
}

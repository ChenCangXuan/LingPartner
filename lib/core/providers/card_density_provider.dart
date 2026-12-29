/// 卡片密度设置（2026-11-10 迁入）。
///
/// 值域只有两档：`normal` / `compact`。按模块分别存（任务板与日历各自可不同密度）。
///
/// ## 与旧工程的差异（只有一处）
///
/// 旧工程用 `app_bottom_sheet.dart` + `app_toggle.dart` 做设置面板 UI，
/// 那两个组件本工程没有。这里**不搬设置面板**——密度值本身照旧存
/// `SharedPreferences`，键名逐字保留（`card_density_<module>`），
/// 换工程后已有用户的设置不丢。
///
/// 面板等设置页迁移时再做；在此之前密度保持用户上次的值，只是暂时没有
/// 界面入口可改。这比「造一个临时面板」好：临时面板被用户看到就要维护。
library;

import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'app_providers.dart';

/// 卡片密度档位。
enum CardDensity { normal, compact }

/// 各模块的密度设置。
///
/// 读 `SharedPreferences` 的 `card_density_<module>`，缺省 `normal`。
/// 键名与旧工程逐字一致——换工程后用户设置不丢。
class CardDensityNotifier extends Notifier<Map<String, CardDensity>> {
  static const String _prefix = 'card_density_';

  /// 参与密度设置的模块 key。
  ///
  /// 旧工程有 finance / food / price / review / knowledge / other / task 七个；
  /// 本工程当前只有 task 有卡片列表，其余键保留读逻辑（有值就读），
  /// 不主动写入。
  static const List<String> _modules = <String>['task'];

  @override
  Map<String, CardDensity> build() {
    final prefs = ref.read(sharedPreferencesProvider);
    final Map<String, CardDensity> result = <String, CardDensity>{};
    for (final String module in _modules) {
      final String? saved = prefs.getString('$_prefix$module');
      result[module] = switch (saved) {
        'compact' => CardDensity.compact,
        _ => CardDensity.normal,
      };
    }
    return result;
  }

  /// 取某模块的密度（未设置时 `normal`）。
  CardDensity of(String module) => state[module] ?? CardDensity.normal;

  /// 在两档之间切换（拷入 UI 的「切换密度」动作用它）。
  Future<void> toggle(String module) async {
    final CardDensity next = of(module) == CardDensity.normal
        ? CardDensity.compact
        : CardDensity.normal;
    await set(module, next);
  }

  /// 设置某模块密度并持久化。
  Future<void> set(String module, CardDensity density) async {
    state = <String, CardDensity>{...state, module: density};
    await ref
        .read(sharedPreferencesProvider)
        .setString('$_prefix$module', density.name);
  }
}

/// 卡片密度 provider。
final cardDensityProvider =
    NotifierProvider<CardDensityNotifier, Map<String, CardDensity>>(
      CardDensityNotifier.new,
    );

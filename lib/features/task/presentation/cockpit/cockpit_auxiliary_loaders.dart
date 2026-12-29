part of 'control_cockpit_controller.dart';

extension _CockpitAuxiliaryLoaders on ControlCockpitController {
  Future<List<RoutineRow>> _loadRoutines() async {
    if (_overrideRoutines != null) {
      return _overrideRoutines!
          .where((RoutineRow r) => r.active == 1 && r.enabled == 1)
          .toList(growable: false);
    }
    final PartnerDataLayer? layer =
        AppRuntimeContainer.instance.partnerDataLayer;
    if (layer == null) return const <RoutineRow>[];
    final String personaKey =
        CompanionProfileStore.resolveActiveKey(layer.personaKeys) ??
        (layer.personaKeys.isNotEmpty
            ? layer.personaKeys.first
            : PartnerPersonaKeys.dafeiyu);
    final RoutineStore store = RoutineStore(database: layer.partnerDatabase);
    final List<RoutineRow> rows = await store.listPage(
      personaKey: personaKey,
      activeOnly: true,
      limit: 20,
    );
    return rows.where((RoutineRow r) => r.enabled == 1).toList(growable: false);
  }

  Future<List<AutomationRule>> _loadAutomationRules() async {
    final AutomationRuleStore? injected = _automationRuleStore;
    if (injected != null) {
      if (injected is FileAutomationRuleStore) {
        await injected.load();
      }
      return ControlCockpitController._enabledRulesFrom(injected);
    }
    final PartnerDataLayer? layer =
        AppRuntimeContainer.instance.partnerDataLayer;
    if (layer == null || layer.filesDir.trim().isEmpty) {
      return const <AutomationRule>[];
    }
    _ownedRuleStore ??= FileAutomationRuleStore(filesDir: layer.filesDir);
    await _ownedRuleStore!.load();
    return ControlCockpitController._enabledRulesFrom(_ownedRuleStore!);
  }
}

part of 'router_assembler.dart';

/// 人物表里的活跃行。
bool _allowsSharedStanding(String personaKey) => activeCompanionNotifier
    .value
    .profileFor(personaKey)
    .includeSharedUserBackground;

Future<({List<PersonRow> scoped, List<PersonRow> own})?> _readStandingPersons(
  PartnerDataLayer layer,
  String personaKey, {
  required bool shared,
}) async {
  try {
    final PersonTable table = PersonTable(
      partnerDatabase: layer.partnerDatabase,
      sharedUserScope: shared,
    );
    return await table.listForStanding(personaKey);
  } catch (error) {
    AppLogger.instance.w(
      '常驻摘要人物表读取失败 ${AppLogger.summarizeError(error)}',
      tag: LogTag.router,
    );
    return null;
  }
}

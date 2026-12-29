import 'persona_keys.dart';

/// The only data a peer can send is a catalogue identifier. URLs, paths and
/// model preferences are never part of the appearance selection.
abstract final class CompanionLook {
  static bool valid(Object? id) =>
      id is String &&
      id != PartnerPersonaKeys.retiredPackId &&
      id != '_placeholder' &&
      id != '_peek' &&
      RegExp(r'^[a-zA-Z0-9][a-zA-Z0-9_-]{0,63}$').hasMatch(id);

  static String effective(String? choice) =>
      valid(choice) ? choice! : PartnerPersonaKeys.defaultPackId;
}

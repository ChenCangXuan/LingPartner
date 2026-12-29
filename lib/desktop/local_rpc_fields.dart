final _identifier = RegExp(r'^[A-Za-z0-9_-]{1,128}$');
bool validRpcId(Object? value) =>
    value is String && _identifier.hasMatch(value);
bool validRpcCount(Object? value) => value is int && value >= 0;
bool positiveRpcInt(Object? value) => value is int && value > 0;

bool validRpcStringList(Object? value) {
  return value is List &&
      value.length <= 32 &&
      value.every((Object? item) => item is String && item.length <= 240);
}

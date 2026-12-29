part of 'partner_desktop_source.dart';

/// 同一配对、同一伙伴、同一游标的最新页读取共用一份进行中的请求。
///
/// 整页与快聊同时打开同一段电脑对话时只产生一次读取。结果仍由各自核对配对与
/// 授权后才展示；失败原样交给每个等待者，不缓存也不自动重试。
class PartnerDesktopReads {
  static final Map<String, Future<Map<String, Object?>>> _inFlight =
      <String, Future<Map<String, Object?>>>{};

  static Future<Map<String, Object?>> newest(
    PartnerDesktopChat chat,
    String persona,
  ) => _shared(
    '${chat.pairingKey}\u0000$persona\u0000newest',
    () => chat.read(persona),
  );

  static Future<Map<String, Object?>> before(
    PartnerDesktopChat chat,
    String persona,
    int cursor,
  ) => _shared(
    '${chat.pairingKey}\u0000$persona\u0000$cursor',
    () => chat.read(persona, cursor: cursor),
  );

  static Future<Map<String, Object?>> _shared(
    String key,
    Future<Map<String, Object?>> Function() run,
  ) {
    final running = _inFlight[key];
    if (running != null) return running;
    final pending = run();
    _inFlight[key] = pending;
    unawaited(
      pending.then<void>((_) {}, onError: (Object _) {}).whenComplete(() {
        if (identical(_inFlight[key], pending)) _inFlight.remove(key);
      }),
    );
    return pending;
  }
}

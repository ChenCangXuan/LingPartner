/// 邮箱账号与授权码的存取（契约 06 §6.3.9）。
///
/// ## 为什么账号信息与授权码分两处存
///
/// 契约 §6.3.9 开头写明：授权码存 Keystore（RouterSecretStore），
/// **不进可热改配置表、不进工具返回值、不进报告**。服务器地址与端口不是秘密，
/// 它们要能在设置页回显，所以落 SharedPreferences；授权码落 Keystore，
/// 只在发信/收信那一刻读出来用。
///
/// 两者用 accountId 关联。账号被删时两处一起删——否则会留下一条
/// 「地址没了但密钥还在」的孤儿记录。
///
/// ## 一条纪律：地址只由账号决定
///
/// 契约 S4：发件人只能是账号自己地址，模型不能指定。本文件把 email 与
/// aliases 收进 MailAccountRecord，工具层只读不写。
library;

import 'dart:convert';

import 'package:enough_mail/enough_mail.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/config/router_secret_store.dart';

/// 一条邮箱账号配置。
class MailAccountRecord {
  const MailAccountRecord({
    required this.accountId,
    required this.email,
    this.displayName = '',
    this.userName = '',
    required this.incomingHost,
    this.incomingPort = 993,
    this.incomingSecurity = 'ssl',
    required this.outgoingHost,
    this.outgoingPort = 465,
    this.outgoingSecurity = 'ssl',
    this.aliases = const <String>[],
    this.sentFolder,
  });

  /// 稳定 id（acc_ 前缀），mailId 里带它。
  final String accountId;

  /// 账号自己地址。**发信 From 只能是它**（S4）。
  final String email;

  final String displayName;

  /// 登录名；空则用 email。
  final String userName;

  final String incomingHost;
  final int incomingPort;

  /// ssl（993 隐式）或 starttls（143）。
  final String incomingSecurity;

  final String outgoingHost;
  final int outgoingPort;

  /// ssl（465 隐式）或 starttls（587）。
  final String outgoingSecurity;

  /// 别名地址，视为「自己」——发给自己永远直发（S3）。
  final List<String> aliases;

  /// 已发送文件夹名（契约 `08` §8.8.2 七项字段之一）。
  ///
  /// **可空是因为「没配过」与「配了空名字」不是一回事**：空表示按服务端
  /// 默认（多半是自动识别 Sent），显式给名字才能落到用户自己建的文件夹。
  final String? sentFolder;

  /// 所有属于本账号的地址（小写），S3 的「永远直发」集合。
  List<String> get selfAddresses => <String>[
    email.toLowerCase(),
    for (final String alias in aliases) alias.toLowerCase(),
  ];

  Map<String, Object?> toJson() => <String, Object?>{
    'accountId': accountId,
    'email': email,
    'displayName': displayName,
    'userName': userName,
    'incomingHost': incomingHost,
    'incomingPort': incomingPort,
    'incomingSecurity': incomingSecurity,
    'outgoingHost': outgoingHost,
    'outgoingPort': outgoingPort,
    'outgoingSecurity': outgoingSecurity,
    'aliases': aliases,
    // 仅配过才写：缺字段的旧数据解析后仍是 null，回写时不该多出空串。
    if (sentFolder != null && sentFolder!.isNotEmpty) 'sentFolder': sentFolder,
  };

  static MailAccountRecord? tryParse(Object? raw) {
    if (raw is! Map) return null;
    final Object? id = raw['accountId'];
    final Object? email = raw['email'];
    final Object? inHost = raw['incomingHost'];
    final Object? outHost = raw['outgoingHost'];
    if (id is! String || id.isEmpty) return null;
    if (email is! String || !email.contains('@')) return null;
    if (inHost is! String || inHost.isEmpty) return null;
    if (outHost is! String || outHost.isEmpty) return null;
    return MailAccountRecord(
      accountId: id,
      email: email,
      displayName:
          raw['displayName'] is String ? raw['displayName'] as String : '',
      userName: raw['userName'] is String ? raw['userName'] as String : '',
      incomingHost: inHost,
      incomingPort: raw['incomingPort'] is int ? raw['incomingPort'] as int : 993,
      incomingSecurity: raw['incomingSecurity'] is String
          ? raw['incomingSecurity'] as String
          : 'ssl',
      outgoingHost: outHost,
      outgoingPort: raw['outgoingPort'] is int ? raw['outgoingPort'] as int : 465,
      outgoingSecurity: raw['outgoingSecurity'] is String
          ? raw['outgoingSecurity'] as String
          : 'ssl',
      aliases: raw['aliases'] is List
          ? <String>[
              for (final Object? item in raw['aliases'] as List)
                if (item is String) item,
            ]
          : const <String>[],
      sentFolder:
          raw['sentFolder'] is String && (raw['sentFolder'] as String).isNotEmpty
          ? raw['sentFolder'] as String
          : null,
    );
  }

  /// 转成 enough_mail 的账号对象。
  ///
  /// **TLS 在这里定死**（M4 / S2）：465 用 SocketType.ssl，587 用
  /// SocketType.starttls。SocketType.plainNoStartTls 是包里唯一能绕过
  /// TLS 的取值，本工程永不使用。
  MailAccount toMailAccount(String password) {
    final MailAuthentication auth = PlainAuthentication(
      userName.isEmpty ? email : userName,
      password,
    );
    return MailAccount.fromManualSettingsWithAuth(
      name: displayName.isEmpty ? email : displayName,
      email: email,
      userName: userName,
      incomingHost: incomingHost,
      outgoingHost: outgoingHost,
      auth: auth,
      incomingPort: incomingPort,
      outgoingPort: outgoingPort,
      incomingSocketType: _socketType(incomingSecurity),
      outgoingSocketType: _socketType(outgoingSecurity),
      aliases: <MailAddress>[
        for (final String alias in aliases) MailAddress(null, alias),
      ],
    );
  }

  static SocketType _socketType(String security) =>
      security == 'starttls' ? SocketType.starttls : SocketType.ssl;
}

/// 账号配置 + 授权码的存取。
abstract class MailAccountStore {
  /// 全部账号（顺序稳定，第一条即默认账号）。
  Future<List<MailAccountRecord>> list();

  Future<MailAccountRecord?> byId(String accountId);

  /// 未指定账号时用第一条。
  Future<MailAccountRecord?> defaultAccount();

  Future<void> save(MailAccountRecord record, {String? password});

  Future<void> remove(String accountId);

  /// 读授权码；没配过返回 null。
  Future<String?> password(String accountId);
}

/// 生产实现：账号落 SharedPreferences，授权码落 RouterSecretStore。
class PrefsMailAccountStore implements MailAccountStore {
  PrefsMailAccountStore({RouterSecretStore? secrets})
    : _secrets = secrets ?? _NoopSecretStore();

  final RouterSecretStore _secrets;

  static const String kAccountsKey = 'phone.mail.accounts';
  static const String kPasswordKeyPrefix = 'mail.password.';

  Future<SharedPreferences> get _prefs => SharedPreferences.getInstance();

  @override
  Future<List<MailAccountRecord>> list() async {
    final SharedPreferences prefs = await _prefs;
    final String? raw = prefs.getString(kAccountsKey);
    if (raw == null || raw.isEmpty) return const <MailAccountRecord>[];
    final Object? decoded;
    try {
      decoded = jsonDecode(raw);
    } on FormatException {
      return const <MailAccountRecord>[];
    }
    if (decoded is! List) return const <MailAccountRecord>[];
    final List<MailAccountRecord> out = <MailAccountRecord>[];
    for (final Object? item in decoded) {
      final MailAccountRecord? rec = MailAccountRecord.tryParse(item);
      if (rec != null) out.add(rec);
    }
    return out;
  }

  @override
  Future<MailAccountRecord?> byId(String accountId) async {
    for (final MailAccountRecord rec in await list()) {
      if (rec.accountId == accountId) return rec;
    }
    return null;
  }

  @override
  Future<MailAccountRecord?> defaultAccount() async {
    final List<MailAccountRecord> all = await list();
    return all.isEmpty ? null : all.first;
  }

  @override
  Future<void> save(MailAccountRecord record, {String? password}) async {
    final List<MailAccountRecord> all = await list();
    final List<MailAccountRecord> next = <MailAccountRecord>[
      for (final MailAccountRecord rec in all)
        if (rec.accountId != record.accountId) rec,
      record,
    ];
    final SharedPreferences prefs = await _prefs;
    await prefs.setString(
      kAccountsKey,
      jsonEncode(<Map<String, Object?>>[
        for (final MailAccountRecord rec in next) rec.toJson(),
      ]),
    );
    if (password != null) {
      await _secrets.write('$kPasswordKeyPrefix${record.accountId}', password);
    }
  }

  @override
  Future<void> remove(String accountId) async {
    final List<MailAccountRecord> all = await list();
    final SharedPreferences prefs = await _prefs;
    await prefs.setString(
      kAccountsKey,
      jsonEncode(<Map<String, Object?>>[
        for (final MailAccountRecord rec in all)
          if (rec.accountId != accountId) rec.toJson(),
      ]),
    );
    await _secrets.delete('$kPasswordKeyPrefix$accountId');
  }

  @override
  Future<String?> password(String accountId) =>
      _secrets.read('$kPasswordKeyPrefix$accountId');
}

/// 没有注入 Keystore 时的占位：读永远 null，写丢弃。
///
/// **不是生产路径**——生产装配必须传 KeystoreSecretStore。
class _NoopSecretStore implements RouterSecretStore {
  @override
  Future<void> write(String key, String plaintext) async {}

  @override
  Future<String?> read(String key) async => null;

  @override
  Future<void> delete(String key) async {}
}

/// 发信闸的判定（契约 S3）。
class MailGateDecision {
  const MailGateDecision.sent({this.waitedMs = 0, this.promptedNow = false})
    : state = 'sent',
      declineReason = null;

  const MailGateDecision.declined(this.declineReason, {this.waitedMs = 0})
    : state = 'declined',
      promptedNow = false;

  const MailGateDecision.timeout({this.waitedMs = 0})
    : state = 'timeout',
      declineReason = 'confirm_timeout',
      promptedNow = false;

  /// sent / declined / timeout（闭集，契约 §6.3.9）。
  final String state;
  final String? declineReason;
  final int waitedMs;
  final bool promptedNow;

  bool get allowed => state == 'sent';
}

/// 新收件人确认请求。
class MailConfirmPrompt {
  const MailConfirmPrompt({
    required this.accountId,
    required this.subject,
    required this.newRecipients,
    required this.timeoutMinutes,
  });

  final String accountId;
  final String subject;

  /// 集合外的新地址（已去重、已小写）。
  final List<String> newRecipients;

  /// 等待上限（契约 S3：最长 10 分钟）。
  final int timeoutMinutes;
}

/// 发信闸：默认不逐封确认，**只有新收件人才弹一次卡**（S3）。
///
/// 已确认地址落 SharedPreferences；用户确认后入集合，下次同地址直发。
abstract class MailRecipientGate {
  Future<MailGateDecision> check({
    required MailAccountRecord account,
    required List<String> recipients,
    required String subject,
    required bool confirmEach,
  });
}

/// 确认卡的 UI 挂钩。App 层注册实现，worker 层不认识 Flutter。
typedef MailConfirmHandler = Future<bool> Function(MailConfirmPrompt prompt);

/// 确认卡挂钩的登记处。
///
/// 为什么是静态：工具层由 Worker 会话在壳内构造，拿不到 widget 树；
/// 而确认卡必须弹在用户当前界面上。App 层在启动时把实现塞进来，
/// 工具层只管调。
abstract final class MailConfirmBridge {
  static MailConfirmHandler? handler;

  static void reset() => handler = null;
}

/// 生产实现。
class PersistentMailRecipientGate implements MailRecipientGate {
  PersistentMailRecipientGate({MailConfirmHandler? handler})
    : _handler = handler ?? MailConfirmBridge.handler;

  final MailConfirmHandler? _handler;

  static const String kConfirmedPrefix = 'phone.mail.confirmed.';

  /// 等待上限（分钟）：契约 S3 写死 10。
  static const int kTimeoutMinutes = 10;

  @override
  Future<MailGateDecision> check({
    required MailAccountRecord account,
    required List<String> recipients,
    required String subject,
    required bool confirmEach,
  }) async {
    final Set<String> confirmedAddresses = await confirmed(account.accountId);
    final Set<String> self = account.selfAddresses.toSet();
    final List<String> fresh = <String>[
      for (final String raw in recipients)
        if (!self.contains(raw.toLowerCase()) &&
            !confirmedAddresses.contains(raw.toLowerCase()))
          raw.toLowerCase(),
    ];
    if (!confirmEach && fresh.isEmpty) {
      return const MailGateDecision.sent();
    }
    final MailConfirmHandler? handler = _handler ?? MailConfirmBridge.handler;
    if (handler == null) {
      // 没有可用的确认 UI：**不能默默发出**（那正是 S3 要拦的），
      // 也不能假装用户在 10 分钟内没按——如实报 declined 并给原因。
      return const MailGateDecision.declined('confirm_ui_unavailable');
    }
    final Stopwatch watch = Stopwatch()..start();
    final Future<bool?> reply = handler(
      MailConfirmPrompt(
        accountId: account.accountId,
        subject: subject,
        newRecipients: fresh,
        timeoutMinutes: kTimeoutMinutes,
      ),
    ).then<bool?>((bool value) => value);
    final bool? approved = await reply.timeout(
      const Duration(minutes: kTimeoutMinutes),
      onTimeout: () => null,
    );
    watch.stop();
    if (approved == null) {
      return MailGateDecision.timeout(waitedMs: watch.elapsedMilliseconds);
    }
    if (!approved) {
      return MailGateDecision.declined(
        'user_declined',
        waitedMs: watch.elapsedMilliseconds,
      );
    }
    final Set<String> merged = await confirmed(account.accountId);
    merged.addAll(fresh);
    await setConfirmed(account.accountId, merged);
    return MailGateDecision.sent(
      waitedMs: watch.elapsedMilliseconds,
      promptedNow: true,
    );
  }

  /// 已确认地址集合（已小写）。
  ///
  /// 公开是为了让「已确认收件人」子页能显示当前集合并手工增删
  /// （`08` §8.8.2）：页面不猜、不复制一份自己的缓存。
  Future<Set<String>> confirmed(String accountId) async {
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    final List<String> raw =
        prefs.getStringList('$kConfirmedPrefix$accountId') ?? const <String>[];
    return raw.map((String e) => e.toLowerCase()).toSet();
  }

  /// **整体覆盖**写入：传空集合即清空。
  ///
  /// 与旧实现的区别在这里：旧代码只做追加（`merged.addAll`），页面删掉
  /// 一个地址后无法表达「删」——覆盖写才让子页的增删是同一件事。
  /// Set 化再排序：去重与小写都在落盘前完成，读回侧不用再兜一次。
  Future<void> setConfirmed(String accountId, Iterable<String> addresses) async {
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    final List<String> next = <String>{
      for (final String raw in addresses)
        if (raw.trim().isNotEmpty) raw.trim().toLowerCase(),
    }.toList()..sort();
    await prefs.setStringList('$kConfirmedPrefix$accountId', next);
  }

  /// 删掉一个地址：下次再发给它要重新确认（`08` §8.8.2）。
  Future<void> forgetConfirmed(String accountId, String address) async {
    final String needle = address.trim().toLowerCase();
    if (needle.isEmpty) return;
    final Set<String> current = await confirmed(accountId);
    if (!current.remove(needle)) return; // 不在集合里就不动盘，不写空差别
    await setConfirmed(accountId, current);
  }
}

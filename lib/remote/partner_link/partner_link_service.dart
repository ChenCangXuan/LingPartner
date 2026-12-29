/// 独立配对的业务门面：发起、加入、撤销与能力检查。
///
/// 账号配对要求两端当前账号与服务来源一致。独立设备配对使用电脑安装公钥的
/// 指纹作为独立范围，经相同的双端握手、数字核对和按项授权，不提供账号登录。
library;

import 'dart:math';
import 'dart:typed_data';

import 'package:uuid/uuid.dart';

import 'partner_link_base.dart';
import 'partner_link_channel.dart';
import 'partner_link_frames.dart';
import 'partner_link_guard.dart';
import 'partner_link_identity.dart';
import 'partner_link_session.dart';
import 'partner_work_route.dart';

part 'partner_account_context.dart';

/// 随机源窄口。生产用 [Random.secure]，测试可注入固定序列。
typedef PartnerLinkRandomBytes = List<int> Function(int length);

List<int> securePartnerLinkBytes(int length) =>
    List<int>.generate(length, (_) => Random.secure().nextInt(256));

/// 配对门面。一台设备一个实例，凭据只落在给定的安全存储里。
class PartnerLinkService {
  PartnerLinkService({
    required this._store,
    required this.deviceLabel,
    required this.devicePlatform,
    required this.appChannel,
    this._accountProvider,
    this._ledger,
    this.workRoute,
    DateTime Function()? now,
    PartnerLinkRandomBytes? randomBytes,
    String Function()? idGenerator,
  }) : _now = now ?? DateTime.now,
       _randomBytes = randomBytes ?? securePartnerLinkBytes,
       _idGenerator = idGenerator ?? const Uuid().v7;

  final PartnerLinkSecretStore _store;
  final PartnerLinkAccountProvider? _accountProvider;
  final PartnerLinkRevocationLedger? _ledger;
  final PartnerWorkRoute? workRoute;
  final DateTime Function() _now;
  final PartnerLinkRandomBytes _randomBytes;
  final String Function() _idGenerator;

  /// 展示名与平台标签只用于展示，不参与任何判定。
  final String deviceLabel;
  final String devicePlatform;
  final String appChannel;

  /// 只读公开存储引用，供上层核对已保存的安装身份。
  PartnerLinkSecretStore get secretStore => _store;

  PartnerLinkIdentity? _identity;

  /// 只读当前已保存的本机身份，不生成、不写入。
  Future<PartnerLinkIdentity?> tryIdentity() =>
      PartnerLinkIdentity.readExisting(
        store: _store,
        label: deviceLabel,
        platform: devicePlatform,
      );

  /// 给同一凭据范围内的授权读取端口使用；调用方不得写台账。
  PartnerLinkRevocationLedger ledgerFor(PartnerLinkStorageScope scope) =>
      _ledger ?? SecurePartnerLinkRevocationLedger(_store, scope);

  /// 本机安装身份。首次调用生成并落安全存储；存储不可用时拒绝，不临时造一个。
  Future<PartnerLinkIdentity> identity() async {
    final PartnerLinkIdentity? cached = _identity;
    if (cached != null) {
      final PartnerLinkIdentity? stored =
          await PartnerLinkIdentity.readExisting(
            store: _store,
            label: deviceLabel,
            platform: devicePlatform,
          );
      if (stored == null || !cached.isSameInstallation(stored)) {
        throw const PartnerLinkRefusal(
          PartnerLinkCode.identityUnverified,
          '本机安装身份已缺失或发生变化，请重新启用本机后再试。',
        );
      }
      return cached;
    }
    final PartnerLinkIdentity loaded = await PartnerLinkIdentity.load(
      store: _store,
      deviceId: _idGenerator(),
      label: deviceLabel,
      platform: devicePlatform,
      randomBytes: _randomBytes,
    );
    _identity = loaded;
    return loaded;
  }

  /// 当前配对凭据。读不到返回 null，损坏一律拒绝。
  Future<PartnerLinkCredential?> current({
    required String account,
    required String origin,
    PartnerLinkAccountProvider? accountProvider,
  }) async {
    final PartnerLinkStorageScope? scope = await _existingScope(
      account,
      origin,
      accountProvider: accountProvider,
    );
    if (scope == null) return null;
    return _currentForScope(scope, accountProvider);
  }

  /// 只在同一次校验内复用刚确认的作用域。读取凭据后仍再次核对账号和安装身份。
  Future<PartnerLinkCredential?> _currentForScope(
    PartnerLinkStorageScope scope,
    PartnerLinkAccountProvider? accountProvider,
  ) async {
    final PartnerLinkCredential? credential = await PartnerLinkCredential.load(
      _store,
      scope,
    );
    await _requirePresence(
      scope,
      expectedIdentity: _identity!,
      accountProvider: accountProvider,
    );
    if (credential == null) return null;
    // 冷启时尚无缓存可比对。同一设备号下换了密钥也不能接管原配对。
    if (credential.localPublicKey != _identity!.publicKey ||
        (credential.origin == nearbyDeviceOrigin &&
            credential.account != _identity!.fingerprint &&
            credential.account != credential.peerFingerprint)) {
      throw const PartnerLinkRefusal(
        PartnerLinkCode.identityUnverified,
        '本机安装身份与配对记录不一致。',
      );
    }
    for (final PartnerLinkRevocation revocation in await _ledgerFor(
      scope,
    ).all()) {
      if (revocation.sessionId == credential.sessionId &&
          revocation.peerDeviceId == credential.peerDeviceId) {
        return null;
      }
    }
    return credential;
  }

  /// 当前可读范围。没有配对时为空，界面据此如实显示。
  Future<Set<PartnerLinkScope>> readableScopes({
    required String account,
    required String origin,
    PartnerLinkAccountProvider? accountProvider,
  }) async => Set.unmodifiable(
    readablePartnerLinkScopes(
      await current(
        account: account,
        origin: origin,
        accountProvider: accountProvider,
      ),
    ).where((scope) => !PartnerLinkScopes.isAction(scope)),
  );

  /// 生成一次性邀请。每次都是新的会话号与挑战。
  Future<PartnerLinkOffer> createOffer({
    required String account,
    required String origin,
    required Set<PartnerLinkScope> scopes,
    required PartnerLinkEndpoint endpoint,
    PartnerLinkAccountProvider? accountProvider,
    Duration ttl = const Duration(minutes: 3),
  }) async {
    _validChannel();
    final String verifiedAccount = _validAccount(account);
    final String normalized = _validOrigin(origin);
    final PartnerLinkAccountProvider? provider =
        accountProvider ?? _accountProvider;
    if (scopes.isEmpty || !PartnerLinkScopes.validActions(scopes)) {
      throw const PartnerLinkRefusal(
        PartnerLinkCode.noCommonScope,
        '请选择完整的授权范围。',
      );
    }
    await _requireAccount(provider, verifiedAccount, normalized);
    if (await current(
          account: verifiedAccount,
          origin: normalized,
          accountProvider: provider,
        ) !=
        null) {
      throw const PartnerLinkRefusal(
        PartnerLinkCode.alreadyLinked,
        '本机已经与一台电脑配对，请先撤销原连接。',
      );
    }
    await _requireAccount(provider, verifiedAccount, normalized);
    final PartnerLinkIdentity self = await identity();
    await _requirePresence(
      PartnerLinkStorageScope(
        account: verifiedAccount,
        origin: normalized,
        deviceId: self.deviceId,
        channel: appChannel,
      ),
      expectedIdentity: self,
      accountProvider: provider,
    );
    if (normalized == nearbyDeviceOrigin &&
        verifiedAccount != self.fingerprint) {
      throw const PartnerLinkRefusal(
        PartnerLinkCode.identityUnverified,
        '电脑身份已变化。',
      );
    }
    return newPartnerLinkOffer(
      identity: self,
      sessionId: _idGenerator(),
      challenge: partnerLinkRandomToken(_randomBytes(32)),
      account: verifiedAccount,
      origin: normalized,
      scopes: scopes,
      endpoint: endpoint,
      now: _now(),
      ttl: ttl,
    );
  }

  /// 发起方：对方接入后完成配对。[approved] 必须是本人明确同意。
  Future<PartnerLinkResult> invite(
    PartnerLinkTransport transport, {
    required PartnerLinkOffer offer,
    required String account,
    required String expectedOrigin,
    required Set<PartnerLinkScope> scopes,
    required bool approved,
    required PartnerLinkManualApproval manualApproval,
    PartnerLinkAccountProvider? accountProvider,
  }) async {
    final PartnerLinkParty party;
    try {
      _validChannel();
      final String verifiedAccount = _validAccount(account);
      final String verifiedOrigin = _validOrigin(expectedOrigin);
      if (offer.account != verifiedAccount || offer.origin != verifiedOrigin) {
        throw const PartnerLinkRefusal(
          PartnerLinkCode.crossAccount,
          '账号或服务来源与电脑邀请不一致。',
        );
      }
      if (verifiedOrigin == nearbyDeviceOrigin &&
          (offer.host.fingerprint != verifiedAccount ||
              offer.origin != verifiedOrigin)) {
        throw const PartnerLinkRefusal(
          PartnerLinkCode.identityUnverified,
          '配对码与电脑身份不一致。',
        );
      }
      final PartnerLinkAccountProvider? provider =
          accountProvider ?? _accountProvider;
      final PartnerLinkStorageScope scope = await _pairingScope(
        verifiedAccount,
        verifiedOrigin,
        accountProvider: provider,
      );
      await _requireUnlinked(scope);
      party = await _party(
        PartnerLinkRole.host,
        account: verifiedAccount,
        scopes: scopes,
        approved: approved,
        manualApproval: manualApproval,
        scope: scope,
        accountProvider: provider,
      );
    } on Object {
      // 还没进入会话就拒绝时对端收不到任何回执，主动断开，避免它空等到超时。
      await _closeTransportQuietly(transport);
      rethrow;
    }
    return party.host(transport, offer: offer);
  }

  /// 应答方：扫码得到邀请后接入。[approved] 必须是本人明确同意。
  Future<PartnerLinkResult> accept(
    PartnerLinkTransport transport, {
    required PartnerLinkOffer offer,
    required String account,
    required String expectedOrigin,
    required Set<PartnerLinkScope> scopes,
    required bool approved,
    required PartnerLinkManualApproval manualApproval,
    PartnerLinkAccountProvider? accountProvider,
  }) async {
    final PartnerLinkParty party;
    try {
      _validChannel();
      final String verifiedAccount = _validAccount(account);
      final String verifiedOrigin = _validOrigin(expectedOrigin);
      if (verifiedOrigin == nearbyDeviceOrigin &&
          (offer.host.fingerprint != verifiedAccount ||
              offer.origin != verifiedOrigin)) {
        throw const PartnerLinkRefusal(
          PartnerLinkCode.identityUnverified,
          '配对码与电脑身份不一致。',
        );
      }
      final PartnerLinkAccountProvider? provider =
          accountProvider ?? _accountProvider;
      final PartnerLinkStorageScope scope = await _pairingScope(
        verifiedAccount,
        verifiedOrigin,
        accountProvider: provider,
      );
      await _requireUnlinked(scope);
      party = await _party(
        PartnerLinkRole.client,
        account: verifiedAccount,
        scopes: scopes,
        approved: approved,
        manualApproval: manualApproval,
        scope: scope,
        accountProvider: provider,
      );
    } on Object {
      await _closeTransportQuietly(transport);
      rethrow;
    }
    return party.join(transport, offer: offer);
  }

  /// 撤销当前配对：删本地凭据并登记撤销，之后旧连接与旧离线指令一律拒绝。
  Future<bool> revoke({
    required String account,
    required String origin,
    String reason = 'owner',
    PartnerLinkAccountProvider? accountProvider,
  }) async {
    final PartnerLinkStorageScope? existing = await _existingScope(
      account,
      origin,
      accountProvider: accountProvider,
    );
    if (existing == null) {
      throw const PartnerLinkRefusal(
        PartnerLinkCode.identityUnverified,
        '本机安装身份已缺失，不能撤销连接。',
      );
    }
    final PartnerLinkStorageScope scope = existing;
    final PartnerLinkCredential? credential = await PartnerLinkCredential.load(
      _store,
      scope,
    );
    await _requirePresence(
      scope,
      expectedIdentity: _identity!,
      accountProvider: accountProvider,
    );
    if (credential == null) return true;
    await workRoute?.pool?.clear();
    return revokePartnerLink(
      store: _store,
      ledger: _ledgerFor(scope),
      scope: scope,
      credential: credential,
      now: _now(),
      reason: reason,
    );
  }

  /// 能力检查。调用方必须给出已认证通道里的真实对端身份与发起时间。
  Future<PartnerLinkVerdict> check(
    PartnerLinkRequest request, {
    PartnerLinkAccountProvider? accountProvider,
  }) async {
    _validChannel();
    if (PartnerLinkScopes.isAction(request.scope)) {
      return const PartnerLinkVerdict.deny(PartnerLinkCode.scopeNotGranted);
    }
    if (partnerLinkAccount(request.account) != request.account ||
        partnerLinkRealm(request.origin) != request.origin) {
      return const PartnerLinkVerdict.deny(PartnerLinkCode.originMismatch);
    }
    PartnerLinkStorageScope? scope;
    try {
      scope = await _existingScope(
        request.account,
        request.origin,
        accountProvider: accountProvider,
      );
    } on PartnerLinkRefusal catch (error) {
      return PartnerLinkVerdict.deny(error.code);
    }
    if (scope == null) {
      return const PartnerLinkVerdict.deny(PartnerLinkCode.notLinked);
    }
    return checkPartnerLinkAccess(
      credential: await _currentForScope(scope, accountProvider),
      request: request,
      ledger: _ledgerFor(scope),
      now: _now(),
    );
  }

  Future<PartnerLinkParty> _party(
    PartnerLinkRole role, {
    required String account,
    required Set<PartnerLinkScope> scopes,
    required bool approved,
    required PartnerLinkManualApproval manualApproval,
    required PartnerLinkStorageScope scope,
    required PartnerLinkAccountProvider? accountProvider,
  }) async {
    final String verifiedAccount = _validAccount(account);
    final PartnerLinkIdentity self = await identity();
    return PartnerLinkParty(
      role: role,
      identity: self,
      decision: PartnerLinkDecision(
        account: verifiedAccount,
        origin: scope.origin,
        allowedScopes: Set.unmodifiable(scopes),
        approved: approved,
        manualApproval: (sas, common) async =>
            PartnerLinkScopes.validActions(common) &&
            await manualApproval(sas, Set.unmodifiable(common)),
      ),
      scope: scope,
      store: _store,
      ledger: _ledgerFor(scope),
      now: _now,
      nextId: _idGenerator,
      presenceCheck: () => _requirePresence(
        scope,
        expectedIdentity: self,
        accountProvider: accountProvider,
      ),
    );
  }

  PartnerLinkRevocationLedger _ledgerFor(PartnerLinkStorageScope scope) =>
      _ledger ?? SecurePartnerLinkRevocationLedger(_store, scope);

  static Future<void> _closeTransportQuietly(
    PartnerLinkTransport transport,
  ) async {
    try {
      await transport.close();
    } on Object {
      // 关闭失败不改变已经做出的拒绝。
    }
  }

  Future<PartnerLinkStorageScope> _pairingScope(
    String account,
    String origin, {
    required PartnerLinkAccountProvider? accountProvider,
  }) async {
    _validChannel();
    final String verifiedAccount = _validAccount(account);
    final String verifiedOrigin = _validOrigin(origin);
    await _requireAccount(accountProvider, verifiedAccount, verifiedOrigin);
    final PartnerLinkIdentity self = await identity();
    final PartnerLinkStorageScope scope = PartnerLinkStorageScope(
      account: verifiedAccount,
      origin: verifiedOrigin,
      deviceId: self.deviceId,
      channel: appChannel,
    );
    await _requirePresence(
      scope,
      expectedIdentity: self,
      accountProvider: accountProvider,
    );
    return scope;
  }

  Future<PartnerLinkStorageScope?> _existingScope(
    String account,
    String origin, {
    PartnerLinkAccountProvider? accountProvider,
  }) async {
    _validChannel();
    final String verifiedAccount = _validAccount(account);
    final String verifiedOrigin = _validOrigin(origin);
    await _requireAccount(
      accountProvider ?? _accountProvider,
      verifiedAccount,
      verifiedOrigin,
    );
    final PartnerLinkIdentity? stored = await PartnerLinkIdentity.readExisting(
      store: _store,
      label: deviceLabel,
      platform: devicePlatform,
    );
    if (stored == null) {
      if (_identity != null) {
        throw const PartnerLinkRefusal(
          PartnerLinkCode.identityUnverified,
          '本机安装身份已被移除，请重新启用本机后再试。',
        );
      }
      return null;
    }
    final PartnerLinkIdentity? cached = _identity;
    if (cached != null && !cached.isSameInstallation(stored)) {
      throw const PartnerLinkRefusal(
        PartnerLinkCode.identityUnverified,
        '本机安装身份已经变化，请重新启用本机后再试。',
      );
    }
    _identity = stored;
    return PartnerLinkStorageScope(
      account: verifiedAccount,
      origin: verifiedOrigin,
      deviceId: stored.deviceId,
      channel: appChannel,
    );
  }

  Future<void> _requireAccount(
    PartnerLinkAccountProvider? provider,
    String expectedAccount,
    String expectedOrigin,
  ) async {
    if (provider == null) {
      throw const PartnerLinkRefusal(
        PartnerLinkCode.identityUnverified,
        '没有可核实的本机账号来源，不能继续配对或读取配对状态。',
      );
    }
    final PartnerLinkAccountContext? current;
    try {
      current = await provider();
    } on Object {
      throw const PartnerLinkRefusal(
        PartnerLinkCode.unavailable,
        '无法确认本机账号仍在场，未继续配对。',
      );
    }
    if (current == null) {
      throw const PartnerLinkRefusal(
        PartnerLinkCode.crossAccount,
        '本机当前账号已退出或授权已撤回。',
      );
    }
    final String? account = partnerLinkAccount(current.account);
    if (account == null || account != expectedAccount) {
      throw const PartnerLinkRefusal(
        PartnerLinkCode.crossAccount,
        '本机当前账号已经切换，未继续配对。',
      );
    }
    final String? origin = partnerLinkRealm(current.origin);
    if (origin == null) {
      throw const PartnerLinkRefusal(
        PartnerLinkCode.originMismatch,
        '本机当前服务来源缺失，未继续配对。',
      );
    }
    if (origin != expectedOrigin) {
      throw const PartnerLinkRefusal(
        PartnerLinkCode.originMismatch,
        '本机当前服务来源已经切换，未继续配对。',
      );
    }
  }

  Future<void> _requirePresence(
    PartnerLinkStorageScope scope, {
    required PartnerLinkIdentity expectedIdentity,
    PartnerLinkAccountProvider? accountProvider,
  }) async {
    _validChannel();
    if (scope.channel != appChannel ||
        scope.deviceId != expectedIdentity.deviceId) {
      throw const PartnerLinkRefusal(
        PartnerLinkCode.identityUnverified,
        '本机安装身份或应用渠道在配对过程中发生了变化。',
      );
    }
    await _requireAccount(
      accountProvider ?? _accountProvider,
      scope.account,
      scope.origin,
    );
    final PartnerLinkIdentity? stored = await PartnerLinkIdentity.readExisting(
      store: _store,
      label: deviceLabel,
      platform: devicePlatform,
    );
    if (stored == null || !expectedIdentity.isSameInstallation(stored)) {
      throw const PartnerLinkRefusal(
        PartnerLinkCode.identityUnverified,
        '本机安装身份已缺失或发生变化，未继续配对。',
      );
    }
  }

  Future<void> _requireUnlinked(PartnerLinkStorageScope scope) async {
    final PartnerLinkCredential? existing = await PartnerLinkCredential.load(
      _store,
      scope,
    );
    if (existing == null) return;
    for (final PartnerLinkRevocation revocation in await _ledgerFor(
      scope,
    ).all()) {
      if (revocation.sessionId == existing.sessionId &&
          revocation.peerDeviceId == existing.peerDeviceId) {
        return;
      }
    }
    throw const PartnerLinkRefusal(
      PartnerLinkCode.alreadyLinked,
      '本机已经与一台电脑配对，请先撤销原连接。',
    );
  }

  String _validAccount(String value) {
    final String? account = partnerLinkAccount(value);
    if (account == null) {
      throw const PartnerLinkRefusal(PartnerLinkCode.crossAccount, '本端账号不合法。');
    }
    return account;
  }

  String _validOrigin(String value) {
    final String? origin = partnerLinkRealm(value);
    if (origin == null) {
      throw const PartnerLinkRefusal(
        PartnerLinkCode.originMismatch,
        '服务来源地址不合法。',
      );
    }
    return origin;
  }

  void _validChannel() {
    if (partnerLinkLabel(appChannel, max: 128) != appChannel) {
      throw const PartnerLinkRefusal(
        PartnerLinkCode.unavailable,
        '应用渠道缺失或不合法，不能启用配对。',
      );
    }
  }

  /// 解析扫码内容。只认本产品的邀请，其它一律拒绝。
  PartnerLinkOffer parseOffer(String scanned) =>
      PartnerLinkOffer.parse(scanned, now: _now().toUtc());

  /// 扫码后、连网前先核对本端账号与来源，避免误扫另一账号的邀请。
  void ensureOfferScope(
    PartnerLinkOffer offer, {
    required String account,
    required String origin,
  }) {
    _validChannel();
    final String verifiedAccount = _validAccount(account);
    final String verifiedOrigin = _validOrigin(origin);
    if (offer.account != verifiedAccount || offer.origin != verifiedOrigin) {
      throw const PartnerLinkRefusal(
        PartnerLinkCode.crossAccount,
        '这个配对码不属于当前账号或服务来源。',
      );
    }
  }

  /// 展示用的当面核对码分组。
  static String formatSas(String sas) =>
      '${sas.substring(0, 3)} ${sas.substring(3)}';

  /// 指纹分组，便于人工核对。
  static String formatFingerprint(String fingerprint) =>
      RegExp(r'.{1,4}')
          .allMatches(fingerprint)
          .map((m) => m.group(0))
          .join(' ');

  /// 供界面如实展示的资料类型名称。
  static String scopeLabel(PartnerLinkScope scope) => switch (scope) {
    PartnerLinkScope.work => '工作与交付',
    PartnerLinkScope.dialogue => '查看电脑上的对话',
    PartnerLinkScope.calendar => '日程',
    PartnerLinkScope.checklist => '清单',
    PartnerLinkScope.reminder => '提醒',
    PartnerLinkScope.note => '笔记',
    PartnerLinkScope.library => '资料',
    PartnerLinkScope.dialogueSend => '发消息请电脑上的伙伴回复',
    PartnerLinkScope.planDecision => '确认伙伴草稿',
    PartnerLinkScope.codexCheck => '负责人只读检查',
    PartnerLinkScope.modelManagement => '管理电脑上的伙伴模型',
    PartnerLinkScope.personalChange => '修改电脑上的个人清单和日程',
    PartnerLinkScope.todoCreation => '伙伴代建待办',
    PartnerLinkScope.noteCreation => '确认新增电脑笔记',
    PartnerLinkScope.noteOriginals => '查看笔记中的图片和文件',
    PartnerLinkScope.libraryCreation => '确认收藏资料',
    PartnerLinkScope.collectionOriginals => '查看对话中收藏的原件',
  };

  static String choiceLabel(
    PartnerLinkScope scope,
    Set<PartnerLinkScope> scopes,
  ) =>
      scope == PartnerLinkScope.checklist &&
          scopes.containsAll(PartnerLinkScopes.schedule)
      ? '查看电脑上的个人清单和日程'
      : scopeLabel(scope);

  static String? choiceHint(
    PartnerLinkScope scope,
    Set<PartnerLinkScope> picked,
  ) => switch (scope) {
    PartnerLinkScope.note when picked.contains(PartnerLinkScope.work) =>
      '在电脑对话中打开已保存的笔记，需要同时允许查看对话。仅可阅读。',
    PartnerLinkScope.dialogueSend
        when !picked.contains(PartnerLinkScope.dialogue) =>
      '先勾选查看对话',
    PartnerLinkScope.modelManagement =>
      '允许手机切换模型、添加或修改服务，并通过电脑发起测试。新服务会收到下一轮对话，调用可能产生费用。手机不能读取已保存的密钥。',
    PartnerLinkScope.codexCheck =>
      !picked.contains(PartnerLinkScope.planDecision)
          ? '先勾选查看对话、发消息和确认草稿'
          : '允许手机查看名册和指定目录、任命负责人，并用电脑账号调用 Codex 检查和追问。可能消耗模型额度。目录另在工作区授权。',
    PartnerLinkScope.planDecision =>
      !picked.contains(PartnerLinkScope.dialogueSend)
          ? '先勾选查看对话和发消息'
          : '可确认或取消交办及不涉及原件的修改。确认待办还需勾选修改个人清单和日程。',
    PartnerLinkScope.personalChange
        when !picked.containsAll(PartnerLinkScopes.schedule) =>
      '先勾选查看个人清单和日程',
    PartnerLinkScope.todoCreation
        when !picked.containsAll(PartnerLinkScopes.todoDependencies) =>
      '先勾选确认伙伴草稿，以及修改电脑上的个人清单和日程',
    PartnerLinkScope.todoCreation =>
      '允许手机同步代建待办偏好、核对完整预告并暂停倒计时。开启倒计时后，符合范围的个人新待办会在完整预告后记下。',
    PartnerLinkScope.noteOriginals
        when !picked.containsAll(PartnerLinkScopes.noteOriginalDependencies) =>
      '先允许查看对话和笔记',
    PartnerLinkScope.noteOriginals => '可从当前对话的笔记结果查看正文引用的原件。其他资料不会开放。',
    PartnerLinkScope.noteCreation
        when !picked.containsAll(PartnerLinkScopes.noteCreationDependencies) =>
      '先勾选查看电脑上的对话、发消息、确认伙伴草稿和查看笔记',
    PartnerLinkScope.noteCreation =>
      '允许本人在手机上核对完整笔记提案并确认新增，同时仅把本次指定的附件插入笔记或保存到电脑资料库。',
    PartnerLinkScope.libraryCreation
        when !picked.containsAll(
          PartnerLinkScopes.libraryCreationDependencies,
        ) =>
      '先勾选查看电脑上的对话、发消息和确认伙伴草稿',
    PartnerLinkScope.libraryCreation =>
      '允许本人在手机上核对并确认只把本轮指定的附件收藏到电脑资料库，不自动收藏其他资料。',
    PartnerLinkScope.collectionOriginals
        when !picked.containsAll(
          PartnerLinkScopes.collectionOriginalDependencies,
        ) =>
      '先勾选查看电脑上的对话、发消息、确认伙伴草稿和确认收藏资料',
    PartnerLinkScope.collectionOriginals => '可从当前对话已核对的收藏结果查看原件。其他资料不会开放。',
    _ => null,
  };

  static String scopeSummary(Set<PartnerLinkScope> scopes) =>
      PartnerLinkScopes.choices(scopes)
          .map((scope) => choiceLabel(scope, scopes))
          .join('、');

  /// 供测试与离线合成验证使用的字节工具。
  static Uint8List decodeKey(String value) => partnerLinkDecodeKey(value);
}

/// LingPartner 电脑版配对页。
///
/// 本页处理 LingPartner 电脑版的配对与交办，不读取 DSH 已配对电脑，
/// 也不把主机授权当作个人资料的授权。手机上由 [PartnerLinkRuntime]
/// 走系统密钥库保管本机身份与配对记录。
library;

import 'dart:async';

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';

import '../../../core/theme/app_icons.dart';
import '../../../widgets/common/app_input.dart';
import 'partner_transfer_options.dart';
import '../../../widgets/common/partner_connection_guide.dart';
import '../../../widgets/common/overlay_reading_guard.dart';
import '../../../ui/partner/partner_desktop_source.dart'
    show PartnerDesktopCache;
import '../../runtime/app_runtime_container.dart';
import '../../../widgets/common/primary_page_scaffold.dart';
import '../../../widgets/common/app_overflow_menu.dart';
import '../../../remote/partner_link/partner_received.dart';
import '../../../remote/partner_link/partner_received_store.dart';
import '../../../remote/partner_link/partner_reply_view.dart';
import '../../../remote/partner_link/partner_results.dart';
import '../../../remote/remote_session_port.dart' show RemoteSessionPort;
import '../../../remote/partner_link/partner_link_account.dart';
import '../../../remote/partner_link/partner_phone_account.dart';
import '../../../remote/partner_link/partner_online_pairing.dart';
import '../../../remote/partner_link/partner_link_base.dart';
import '../../../remote/partner_link/partner_link_frames.dart';
import '../../../remote/partner_link/partner_link_identity.dart';
import '../../../remote/partner_link/partner_link_runtime.dart';
import '../../../remote/partner_link/partner_local_link.dart';
import '../../../remote/partner_link/partner_link_service.dart';
import '../../../remote/partner_link/partner_link_session.dart';
import '../../../remote/partner_link/partner_link_transport.dart';
import '../../../remote/partner_link/partner_office_reads.dart';
import '../../../remote/partner_link/partner_work_cache.dart';
import '../../../remote/partner_link/partner_phone_work_progress.dart';
import '../../../remote/partner_link/partner_phone_work_status.dart';
import '../../../remote/partner_link/partner_work_editor.dart';
import '../../../remote/partner_link/partner_work_editor_store.dart';
import '../../../remote/partner_link/partner_work_preview.dart';
import '../../../remote/partner_link/partner_work_recent.dart';
import '../../../remote/partner_link/partner_work_view.dart';
import '../../../widgets/common/app_confirm_dialog.dart';
import '../../../widgets/common/app_button.dart';
import '../../../widgets/common/connected_computer_line.dart';
import '../../../core/extensions/context_extension.dart';
import '../../../core/theme/app_icon_size.dart';
import '../../../core/theme/app_spacing.dart';
import '../settings_index.dart';
import '../settings_workspaces_page.dart';
import '../settings_page_shell.dart';
import '../settings_rows.dart';
import 'partner_link_scan_dialog.dart';
import 'partner_link_sheet.dart';
import 'settings_remote_account_page.dart';

part 'computer_work_page.dart';
part 'settings_remote_hosts_page.dart';
part 'settings_host_kit_page.dart';
part 'partner_link_enrollment.dart';

const String _accountUnavailableStatus = '请先登录与电脑相同的账号。';
const String _credentialUnknownStatus = '暂时读不到本机配对记录，请稍后重新打开本页核对。';

/// 独立配对页。
class PartnerLinkPage extends StatefulWidget {
  const PartnerLinkPage({
    super.key,
    this.workOnly = false,
    this.compose = false,
    this.service,
    this.scanOverride,
    this.scanDialogBuilder,
    this.accountProvider,
    this.transportConnector = const PartnerLinkTcpTransportConnector(),
    this.portProvider,
    this.now,
    this.phoneWorkStatusReader,
    this.receivedStore,
    this.receivedAccountRevision,
  });

  final bool workOnly, compose;

  /// 生产留空，和冷启动共用本机配对服务。
  final PartnerLinkService? service;

  /// 测试注入的扫码结果；生产走相册识图。
  final Future<String?> Function()? scanOverride;

  /// 自定义扫码面板（例如桌面或无相机环境）；缺省走相机/相册/粘贴面板。
  final Future<String?> Function(BuildContext context)? scanDialogBuilder;

  /// 本机已核实的账号来源。默认每次从当前登录态读取。
  final PartnerLinkAccountProvider? accountProvider;

  /// 正式配对通道。测试可注入替身，生产固定走项目传输契约。
  final PartnerLinkTransportConnector transportConnector;

  /// 指定登录来源时只读该来源，退出后不借用其他账号。
  final RemoteSessionPort? Function()? portProvider;

  /// 测试注入的当前时间。
  final DateTime Function()? now;

  /// 可选：只核对这台手机在当前配对下发起的交办现状。
  final PartnerPhoneWorkStatusReader? phoneWorkStatusReader;

  /// 可选：测试或嵌入时沿用同一份本机接收记录。
  final PartnerReceivedStore? receivedStore;

  /// 可选：账号切换时与接收页共用同一监听。
  final ValueListenable<int>? receivedAccountRevision;

  @override
  State<PartnerLinkPage> createState() => _PartnerLinkPageState();
}

class _PartnerLinkPageState extends State<PartnerLinkPage> {
  PartnerLinkService? _service;
  PartnerLinkCredential? _credential;
  String _idea = '';
  String _message = '';
  String _status = '正在读取';
  String _workStatus = '';
  PartnerLinkAccountContext? _account;
  bool _busy = false;
  int _refreshGeneration = 0;
  int _phoneWorkRefresh = 0;
  int? _readingBoard;
  bool _boardSnapshot = false;
  PartnerReceivedStore? _receivedStore;

  PartnerReceivedStore get _workReceivedStore =>
      widget.receivedStore ?? (_receivedStore ??= newPartnerReceivedStore());

  DateTime get _now => (widget.now ?? DateTime.now)();

  bool get _usesRuntime =>
      widget.service == null &&
      widget.accountProvider == null &&
      widget.portProvider == null &&
      widget.now == null;

  PartnerLinkAccountProvider get _accountProvider {
    final provided = widget.accountProvider;
    if (provided != null) {
      return provided;
    }
    final port = widget.portProvider;
    if (port == null) {
      return PartnerLinkRuntime.accountProvider;
    }
    return remotePartnerLinkAccountProvider(() async => port()?.currentUser());
  }

  PartnerLinkService? _resolveService() {
    final injected = widget.service;
    if (injected != null) {
      return injected;
    }
    try {
      if (_usesRuntime) {
        return PartnerLinkRuntime.service;
      }
      return _service ??= PhonePartnerLink(
        accountProvider: _accountProvider,
        now: widget.now,
      ).service;
    } on Object {
      return null;
    }
  }

  @override
  void initState() {
    super.initState();
    unawaited(_refresh());
  }

  void _showStorageUnavailable() {
    if (!mounted) {
      return;
    }
    setState(() {
      _account = null;
      _credential = null;
      _status = '这台设备暂时无法安全保存配对资料，不能配对';
      _message = '';
    });
  }

  void _showAccountUnavailable() {
    if (!mounted) {
      return;
    }
    setState(() {
      _account = null;
      _credential = null;
      _status = _usesRuntime ? '尚未配对' : _accountUnavailableStatus;
      _message = '';
    });
  }

  bool _credentialMatches(
    PartnerLinkCredential credential,
    PartnerLinkAccountContext account,
  ) =>
      credential.account == account.account &&
      credential.origin == account.origin;

  // 只回读本次配对的本机地址。能读到地址不表示已连上电脑。
  Future<void> _refresh({PartnerLinkCredential? expected}) async {
    final int generation = ++_refreshGeneration;
    final PartnerLinkService? service = _resolveService();
    if (service == null) {
      if (mounted && generation == _refreshGeneration) {
        _showStorageUnavailable();
      }
      return;
    }
    final PartnerLinkAccountContext? account = await _readVerifiedAccount();
    if (!mounted || generation != _refreshGeneration) {
      return;
    }
    if (account == null ||
        (expected != null && !_credentialMatches(expected, account))) {
      _showAccountUnavailable();
      return;
    }
    try {
      final PartnerLinkCredential? credential = await service.current(
        account: account.account,
        origin: account.origin,
        accountProvider: widget.accountProvider,
      );
      if (!mounted || generation != _refreshGeneration) {
        return;
      }
      if (credential != null && !_credentialMatches(credential, account)) {
        _showAccountUnavailable();
        return;
      }
      final hasWork =
          credential != null &&
          credential.scopes.contains(PartnerLinkScope.work);
      final issue = hasWork && !widget.workOnly
          ? await _addressIssue(PartnerWorkPreview(service, credential))
          : null;
      if (!mounted || generation != _refreshGeneration) {
        return;
      }
      final current = await _readVerifiedAccount();
      if (!mounted || generation != _refreshGeneration) {
        return;
      }
      if (!_sameAccount(account, current)) {
        _showAccountUnavailable();
        return;
      }
      setState(() {
        _account = account;
        _credential = credential;
        if (credential == null || _previewSession != credential.sessionId) {
          _preview = null;
          _previewSession = null;
          _boardSnapshot = false;
        }
        _status = credential == null ? '还没有配对' : '本机已保存配对';
        _workStatus =
            issue ??
            (credential == null
                ? null
                : service.workRoute?.lastConnection(credential)) ??
            '尚未验证。点「查看电脑工作」确认能否连接。';
        if (expected != null) {
          _message = credential == null
              ? '本机未保存这次配对。若电脑已保存，请先在电脑上撤销，再重新扫码。'
              : !credential.isSameCredential(expected)
              ? '配对记录已变化，请核对当前电脑身份。'
              : '本机已保存配对，请在电脑上核对配对结果。';
        }
      });
      if (widget.workOnly && !widget.compose && hasWork) {
        await _readComputerWork(credential);
      }
    } on Object catch (error) {
      final PartnerLinkAccountContext? current = await _readVerifiedAccount();
      if (!mounted || generation != _refreshGeneration) {
        return;
      }
      if (!_sameAccount(account, current) ||
          (error is PartnerLinkRefusal &&
              (error.code == PartnerLinkCode.crossAccount ||
                  error.code == PartnerLinkCode.originMismatch))) {
        _showAccountUnavailable();
        return;
      }
      setState(() {
        _account = account;
        _credential = null;
        _message = '';
        _status = _credentialUnknownStatus;
      });
    }
  }

  PartnerLinkAccountContext? _normalizeAccount(
    PartnerLinkAccountContext? account,
  ) {
    if (account == null) {
      return null;
    }
    final String? accountName = partnerLinkAccount(account.account);
    final String? origin = partnerLinkRealm(account.origin);
    if (accountName == null || origin == null) {
      return null;
    }
    if (account.account != accountName || account.origin != origin) {
      return PartnerLinkAccountContext(account: accountName, origin: origin);
    }
    return account;
  }

  Future<PartnerLinkAccountContext?> _readVerifiedAccount() async {
    try {
      return _normalizeAccount(await _accountProvider());
    } on Object {
      return null;
    }
  }

  bool _sameAccount(
    PartnerLinkAccountContext? left,
    PartnerLinkAccountContext? right,
  ) =>
      left != null &&
      right != null &&
      left.account == right.account &&
      left.origin == right.origin;

  bool _configuringTravel = false;
  WorkPreview? _preview;
  String? _previewSession;

  void _updateWork(VoidCallback change) {
    if (mounted) {
      setState(change);
    }
  }

  Future<void> _revoke() async {
    final PartnerLinkService? service = _resolveService();
    final PartnerLinkAccountContext? account = _account;
    final PartnerLinkCredential? credential = _credential;
    if (service == null) {
      _showStorageUnavailable();
      return;
    }
    if (credential == null ||
        account == null ||
        !_credentialMatches(credential, account) ||
        _busy) {
      if (account == null) {
        _showAccountUnavailable();
      }
      return;
    }
    final bool? confirmed = await AppConfirmDialog.show(
      context,
      title: '撤销与这台电脑的连接？',
      content: '本机会立即停止接受这台电脑。电脑端是否也已撤销，本机目前无法确认。',
      confirmLabel: '撤销连接',
      destructive: true,
      irreversible: false,
    );
    if (confirmed != true || !mounted) {
      return;
    }
    setState(() => _busy = true);
    try {
      final PartnerLinkAccountContext? current = await _readVerifiedAccount();
      if (!mounted) {
        return;
      }
      if (!_sameAccount(account, current)) {
        _showAccountUnavailable();
        return;
      }
      final usesRuntime = _usesRuntime;
      final bool localCleared = await service.revoke(
        account: account.account,
        origin: account.origin,
        accountProvider: widget.accountProvider,
      );
      // 即使旧值未能删除，撤销记录写成后也必须停止当前授权。
      if (usesRuntime) {
        await PartnerLinkRuntime.stopSync(revoked: credential);
        final root = AppRuntimeContainer.instance.partnerDataLayer?.filesDir;
        if (root != null) {
          await PartnerDesktopCache.clearRoot(root).catchError((Object _) {});
        }
      }
      if (!mounted) {
        return;
      }
      final PartnerLinkAccountContext? after = await _readVerifiedAccount();
      if (!mounted) {
        return;
      }
      if (!account.nearby && !_sameAccount(account, after)) {
        _showAccountUnavailable();
        return;
      }
      if (account.nearby && localCleared) {
        await NearbyDeviceLink(service).forget(credential);
        if (usesRuntime) {
          await PartnerPhoneAccount.releasePairedService(
            credential,
            service.secretStore,
          );
        }
      }
      if (!mounted) {
        return;
      }
      setState(() {
        _credential = null;
        _message = localCleared
            ? '本机已停止接受这台电脑。电脑端尚未确认撤销，请到电脑上检查。'
            : '本机已停止接受这台电脑，但还有部分记录没清干净。请重新打开本页检查，电脑端尚未确认撤销。';
      });
    } on Object {
      if (!mounted) {
        return;
      }
      setState(() {
        _message = '撤销没有成功，请再试一次';
      });
    } finally {
      if (mounted) {
        setState(() => _busy = false);
      }
    }
    if (mounted) {
      await _refresh();
    }
  }

  @override
  Widget build(BuildContext context) => widget.workOnly
      ? _body(context)
      : OverlayReadingGuard(child: _body(context));

  Widget _body(BuildContext context) {
    final int slot = SettingsPageId.remoteHosts.colorSlot;
    final PartnerLinkCredential? credential = _credential;
    final PartnerLinkAccountContext? account = _account;
    final PartnerLinkCredential? shownCredential =
        credential != null &&
            account != null &&
            _credentialMatches(credential, account)
        ? credential
        : null;
    final service = account == null ? null : _resolveService();
    final edits =
        account == null ||
            service == null ||
            _status == _credentialUnknownStatus
        ? null
        : PartnerWorkEdits(
            owner:
                widget.workOnly &&
                _usesRuntime &&
                shownCredential?.scopes.containsAll(PartnerLinkScopes.all) ==
                    true,
            service: service,
            account: account,
            credential: shownCredential,
            connector: widget.transportConnector,
            accountProvider: () async {
              final current = await _readVerifiedAccount();
              if (!mounted ||
                  !_sameAccount(account, current) ||
                  (shownCredential == null
                      ? _credential != null
                      : _credential?.isSameCredential(shownCredential) !=
                            true)) {
                return null;
              }
              return current;
            },
          );
    if (widget.workOnly) {
      return _computerWork(edits, shownCredential);
    }
    if (_usesRuntime &&
        shownCredential == null &&
        _status != '正在读取' &&
        _status != _credentialUnknownStatus &&
        _resolveService() != null) {
      return _UnpairedComputerPage(scan: _scan, busy: _busy, message: _message);
    }
    return SettingsPageShell(
      title: _usesRuntime ? '电脑与配对' : '与电脑配对',
      child: SettingsPageBody(
        children: <Widget>[
          SettingsCard(
            title: 'LingPartner 电脑版',
            rows: <Widget>[
              SettingsInfoRow(label: '状态', value: _status),
              if (_status == _accountUnavailableStatus)
                SettingsRow(
                  rowKey: const ValueKey<String>(
                    'settings.partnerLink.account',
                  ),
                  icon: AppIcons.remoteAccount,
                  title: '登录或检查账号',
                  subtitle: '两台设备需使用同一服务地址',
                  onTap: _busy
                      ? null
                      : () async {
                          await Navigator.of(context).push(
                            MaterialPageRoute<void>(
                              builder: (_) => const SettingsRemoteAccountPage(),
                            ),
                          );
                          if (mounted) {
                            await _refresh();
                          }
                        },
                  colorSlot: slot,
                ),
              if (shownCredential != null) ...<Widget>[
                if (shownCredential.scopes.contains(PartnerLinkScope.work))
                  SettingsInfoRowStacked(label: '工作连接', value: _workStatus),
                if (_usesRuntime)
                  SettingsRow(
                    rowKey: const ValueKey('settings.partnerLink.identity'),
                    icon: AppIcons.security,
                    title: '核对电脑身份',
                    subtitle: '查看设备指纹',
                    colorSlot: slot,
                    onTap: () => AppConfirmDialog.show(
                      context,
                      title: '电脑身份',
                      content: PartnerLinkService.formatFingerprint(
                        shownCredential.peerFingerprint,
                      ),
                      confirmLabel: '知道了',
                      destructive: false,
                      irreversible: false,
                    ),
                  )
                else
                  SettingsInfoRow(
                    label: '电脑身份',
                    value: PartnerLinkService.formatFingerprint(
                      shownCredential.peerFingerprint,
                    ),
                    monoValue: true,
                  ),
                if (shownCredential.origin == nearbyDeviceOrigin &&
                    _usesRuntime &&
                    shownCredential.scopes.containsAll(PartnerLinkScopes.all))
                  FutureBuilder<PartnerServerPin?>(
                    future: PartnerServerPin.read(
                      _resolveService()!.secretStore,
                      shownCredential,
                    ),
                    builder: (context, state) => SettingsRow(
                      rowKey: const ValueKey<String>(
                        'settings.partnerLink.travel',
                      ),
                      icon: AppIcons.remoteHost,
                      title: _configuringTravel
                          ? '正在检查外出连接'
                          : state.hasData
                          ? '已配置外出连接'
                          : '仅同网可用',
                      subtitle: _configuringTravel
                          ? '正在核对电脑提供的服务，其他操作仍可用'
                          : state.hasData
                          ? '点按测试服务能否连到这台电脑'
                          : '点按从同网电脑取得连接设置',
                      colorSlot: slot,
                      onTap: _busy || _configuringTravel
                          ? null
                          : () => _configureTravel(shownCredential),
                    ),
                  )
                else if (shownCredential.origin == nearbyDeviceOrigin)
                  const SettingsInfoRow(label: '连接方式', value: '局域网设备配对')
                else
                  SettingsInfoRow(label: '账号', value: shownCredential.account),
                SettingsInfoRowStacked(
                  label: '手机可用的功能',
                  value:
                      shownCredential.scopes.containsAll(PartnerLinkScopes.all)
                      ? '本人设备 · 全部功能'
                      : shownCredential.scopes.isEmpty
                      ? '未选择'
                      : PartnerLinkService.scopeSummary(shownCredential.scopes),
                ),
              ],
              if (_usesRuntime &&
                  shownCredential != null &&
                  shownCredential.scopes.containsAll(PartnerLinkScopes.all))
                SettingsRow(
                  icon: AppIcons.folder,
                  title: '工作区',
                  subtitle: '选择电脑文件夹，查看负责人和工作会话',
                  colorSlot: slot,
                  onTap: _busy
                      ? null
                      : () => Navigator.of(context).push<void>(
                          MaterialPageRoute(
                            builder: (_) => ComputerWorkspacesPage(
                              session: shownCredential.sessionId,
                            ),
                          ),
                        ),
                ),
              if (!_usesRuntime || shownCredential == null)
                SettingsRow(
                  rowKey: const ValueKey<String>('settings.partnerLink.scan'),
                  icon: AppIcons.scan,
                  title: '扫描电脑上的配对码',
                  subtitle: _usesRuntime
                      ? '同网扫码，核对六位数字后自动使用电脑的连接设置'
                      : account == null
                      ? '登录后可扫码'
                      : '先选功能，再核对六位数字',
                  onTap: _busy || (account == null && !_usesRuntime)
                      ? null
                      : _scan,
                  colorSlot: slot,
                ),
              if (shownCredential != null)
                SettingsRow(
                  rowKey: const ValueKey<String>('settings.partnerLink.revoke'),
                  icon: AppIcons.unlink,
                  title: '撤销连接',
                  subtitle: '本机将停止接受这台电脑',
                  onTap: _busy ? null : _revoke,
                  colorSlot: slot,
                ),
            ],
            footnote: _usesRuntime
                ? '同网可直接连接。外出连接使用电脑上的服务配置。'
                : '配对前会先核验本机账号，未核验时不能扫描。',
          ),
          if (_usesRuntime) ...[
            const PartnerConnectionGuide(),
            const PartnerTransferOptions(),
          ],
          if (edits != null)
            SettingsCard(
              title: '接续电脑',
              rows: [
                SettingsRow(
                  rowKey: const ValueKey('settings.partnerLink.create'),
                  icon: AppIcons.editSquare,
                  title: '新交办',
                  subtitle: edits.actions == null
                      ? '先存草稿，配对并选择「工作与交付」后再发送'
                      : '写下要求，稍后在电脑上确认',
                  onTap: _busy
                      ? null
                      : () => openPartnerWorkEditor(context, edits),
                  colorSlot: slot,
                ),
                SettingsRow(
                  rowKey: const ValueKey('settings.partnerLink.receive'),
                  title: '接收成品',
                  icon: AppIcons.download,
                  onTap: () => _files(edits),
                  colorSlot: slot,
                ),
                if (shownCredential != null && edits.actions != null) ...[
                  SettingsRow(
                    rowKey: const ValueKey<String>('settings.partnerLink.work'),
                    icon: AppIcons.navChecklist,
                    title: '查看电脑工作',
                    subtitle: '查看进度、修改要求或申请暂停',
                    onTap: _busy
                        ? null
                        : () => _readComputerWork(shownCredential),
                    colorSlot: slot,
                  ),
                  SettingsRow(
                    rowKey: const ValueKey('settings.partnerLink.receipts'),
                    icon: AppIcons.receipt,
                    title: '请求与回执',
                    subtitle: '查看哪些还在等你确认',
                    onTap: _busy
                        ? null
                        : () => openPartnerWorkHistory(context, edits),
                    colorSlot: slot,
                  ),
                ],
              ],
            ),
          if (shownCredential != null &&
              edits != null &&
              edits.actions != null &&
              _previewSession == shownCredential.sessionId &&
              _preview != null &&
              _preview!.items.isNotEmpty)
            PartnerWorkCard(
              preview: _preview!,
              busy: _busy || _boardSnapshot,
              edits: edits,
              loadDetail: (id) async {
                bool current() =>
                    mounted &&
                    _previewSession == shownCredential.sessionId &&
                    _credential?.isSameCredential(shownCredential) == true;
                if (!current()) {
                  throw const PartnerLinkRefusal(
                    PartnerLinkCode.staleSession,
                    '配对已变化',
                  );
                }
                final detail = await edits.detail(id);
                if (!current()) {
                  throw const PartnerLinkRefusal(
                    PartnerLinkCode.staleSession,
                    '配对已变化',
                  );
                }
                return detail;
              },
            ),
          if (!_usesRuntime || _message.isNotEmpty)
            SettingsCard(
              title: '结果',
              rows: <Widget>[
                SettingsInfoRow(
                  label: '最近操作',
                  value: _message.isEmpty ? '暂无' : _message,
                ),
              ],
            ),
        ],
      ),
    );
  }
}

/// 打开独立配对页。
Future<void> openPartnerLinkPage(BuildContext context) => Navigator.of(context)
    .push(
      MaterialPageRoute<void>(
        builder: (BuildContext _) => const PartnerLinkPage(),
      ),
    );

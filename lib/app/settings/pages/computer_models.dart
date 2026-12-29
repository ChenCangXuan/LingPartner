import 'dart:async';

import 'package:flutter/material.dart';

import '../../../core/config/router_model_config.dart';
import '../../../core/theme/app_icons.dart';
import '../../../remote/partner_link/partner_device_exchange.dart';
import '../../../remote/partner_link/partner_link_base.dart';
import '../../../remote/partner_link/partner_link_transport.dart';
import '../../../remote/partner_link/partner_work_preview.dart';
import '../../../widgets/common/partner_model_manager.dart';
import '../../../widgets/common/partner_model_picker.dart';
import '../../../widgets/common/partner_model_usage_row.dart';
import '../../runtime/app_runtime_container.dart';
import '../settings_page_shell.dart';
import '../settings_rows.dart';
import 'paired_computer.dart';
import 'partner_link_page.dart';

class ComputerModelsPage extends StatefulWidget {
  const ComputerModelsPage({
    super.key,
    required this.showPhone,
    this.phoneTarget,
  });

  /// 仅由上层提供已绑定到本机和当前账号的目标，不使用电脑的管理权限代替。
  final PartnerModelTarget? phoneTarget;
  final VoidCallback showPhone;
  @override
  State<ComputerModelsPage> createState() => _ComputerModelsState();
}

class _ComputerModelsState extends State<ComputerModelsPage> {
  final _account = AppRuntimeContainer.instance.remoteAccountRevision;
  PartnerWorkPreview? _preview;
  ModelValues? _book;
  String? _problem;
  bool _reading = false, _editing = false;
  Timer? _sync;
  int _epoch = 0;
  @override
  void initState() {
    super.initState();
    _account.addListener(_change);
    _read();
    _sync = Timer.periodic(const Duration(seconds: 12), (_) {
      if (mounted &&
          !_editing &&
          !_reading &&
          _preview != null &&
          TickerMode.valuesOf(context).enabled) {
        _read();
      }
    });
  }

  @override
  void dispose() {
    _sync?.cancel();
    _account.removeListener(_change);
    super.dispose();
  }

  void _change() {
    ++_epoch;
    setState(() {
      _book = null;
      _preview = null;
      _problem = null;
      _reading = false;
    });
    _read();
  }

  ModelCommand _command(PartnerWorkPreview preview) {
    final epoch = _epoch;
    final exchange = PartnerDeviceExchange(preview);
    return (request) async {
      if (!mounted || epoch != _epoch) throw StateError('配对已改变');
      final reply = await exchange.call(
        const PartnerLinkTcpTransportConnector(),
        'desktop.models',
        request,
      );
      if (!mounted || epoch != _epoch) throw StateError('配对已改变');
      return reply;
    };
  }

  Future<void> _read() async {
    final epoch = _epoch;
    if (_reading) return;
    _reading = true;
    try {
      final preview = await currentComputer();
      if (!mounted || epoch != _epoch) return;
      if (preview == null ||
          !preview.credential.scopes.containsAll(
            PartnerLinkScopes.modelScopes,
          )) {
        setState(() {
          _preview = null;
          _book = null;
          _problem = preview == null
              ? '连接电脑，在两端允许管理伙伴模型。'
              : '此次配对未授权管理模型。可在两端重新配对并勾选此项。';
        });
        return;
      }
      if (_preview?.credential.sessionId != preview.credential.sessionId) {
        _book = null;
      }
      _preview = preview;
      final result = await _command(preview)({'action': 'read'});
      if (!mounted || epoch != _epoch) return;
      if (result['error'] != null ||
          result['version'] is! int ||
          result['sources'] is! List) {
        throw const FormatException();
      }
      setState(() {
        _book = result;
        _problem = null;
      });
    } catch (_) {
      if (mounted && epoch == _epoch) {
        setState(() {
          _problem = '暂时联系不上电脑，请检查连接后重试。';
        });
      }
    } finally {
      if (mounted && epoch == _epoch) {
        setState(() {
          _reading = false;
        });
      }
    }
  }

  Future<void> _open({ModelValues? source, bool partner = false}) async {
    if (_editing) return;
    _editing = true;
    try {
      final preview = _preview;
      if (preview == null) {
        await openPartnerLinkPage(context);
      } else if (partner) {
        await PartnerModelPicker.open(
          context,
          _command(preview),
          desktop: false,
        );
      } else {
        await PartnerModelManager.open(
          context,
          _command(preview),
          initialSource: source,
          add: source == null,
        );
      }
      if (mounted) await _read();
    } finally {
      _editing = false;
    }
  }

  @override
  Widget build(BuildContext context) => ComputerModelsView(
    key: ValueKey(_epoch),
    phoneTarget: widget.phoneTarget,
    showPhone: widget.showPhone,
    directory: _book,
    problem: _problem,
    scopes: _preview?.credential.scopes ?? const {},
    onPair: () => _open(),
    onRetry: _read,
    onManage: (source) => _open(source: source),
    onSelectPartner: () => _open(partner: true),
  );
}

/// 设置整页只呈现当前授权范围和已回读的目录。手机用途与电脑的连接状态分开。
class ComputerModelsView extends StatelessWidget {
  const ComputerModelsView({
    super.key,
    required this.showPhone,
    required this.directory,
    required this.problem,
    required this.scopes,
    required this.onPair,
    required this.onRetry,
    required this.onManage,
    required this.onSelectPartner,
    this.phoneTarget,
  });

  final PartnerModelTarget? phoneTarget;
  final VoidCallback showPhone, onPair, onRetry, onSelectPartner;
  final ValueChanged<ModelValues?> onManage;
  final ModelValues? directory;
  final Set<PartnerLinkScope> scopes;
  final String? problem;

  @override
  Widget build(BuildContext context) {
    final target = phoneTarget;
    final canManage = scopes.containsAll(PartnerLinkScopes.modelScopes);
    final book = canManage ? directory : null;
    final suppliers = sourcesOf(book);
    final ready = problem == null && canManage && directory != null;
    final inChat = scopes.containsAll(PartnerLinkScopes.sendScopes);
    final selected = RouterModelConfig.tryParse(book?['selected']);
    final source = suppliers
        .where((item) => item['id'] == book?['current'])
        .firstOrNull;
    // 只获模型管理权限的配对无法使用对话输入区，保留原来的切换入口。
    final pickHere = ready && !inChat && suppliers.isNotEmpty;
    return SettingsPageShell(
      title: '大脑与模型',
      child: SettingsPageBody(
        children: [
          SettingsCard(
            title: '模型供应商',
            rows: [
              if (problem != null)
                SettingsRow(
                  icon: AppIcons.monitor,
                  title: canManage ? '重新连接' : '设备与配对',
                  subtitle: problem,
                  onTap: canManage ? onRetry : onPair,
                )
              else if (!ready)
                const SettingsInfoRow(label: '供应商', value: '正在读取…'),
              for (final source in suppliers)
                if (ready)
                  SupplierRow(source: source, onTap: () => onManage(source))
                else
                  SettingsInfoRow(label: sourceName(source), value: '上次读取'),
              if (ready)
                SettingsRow(
                  icon: AppIcons.add,
                  title: '添加供应商',
                  onTap: () => onManage(null),
                ),
              if (pickHere)
                SettingsRow(
                  icon: AppIcons.aiModel,
                  title: '选择伙伴模型',
                  subtitle: [
                    if (selected != null && book != null)
                      modelUsageLabel(
                        source == null
                            ? selected.providerDisplayName
                            : sourceName(source),
                        selectedName(book, selected),
                        effort: selected.reasoningEffort,
                        adjustable: selected.supportedEfforts.isNotEmpty,
                      ),
                    '需电脑在线，影响两端伙伴和跟随的负责人。',
                  ].join('\n'),
                  onTap: onSelectPartner,
                ),
            ],
          ),
          SettingsCard(
            title: '这台手机',
            rows: [
              if (target != null &&
                  !target.isLead &&
                  target.id.trim().isNotEmpty)
                PartnerModelUsageRow(
                  key: ValueKey(book?['version']),
                  target: target,
                  onClosed: ready && target.manage != null ? onRetry : null,
                ),
              SettingsRow(
                icon: AppIcons.sliders,
                title: '本机设置与用量',
                subtitle: '配置本机调用的模型，查看用量',
                onTap: showPhone,
              ),
            ],
          ),
        ],
      ),
    );
  }
}

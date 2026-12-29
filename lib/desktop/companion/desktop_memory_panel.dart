import 'package:flutter/material.dart';
import 'package:uuid/uuid.dart';

import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_spacing.dart';
import '../../widgets/common/app_button.dart';
import '../../widgets/common/app_center_dialog.dart';
import '../../widgets/common/app_confirm_dialog.dart';
import '../../widgets/common/app_loading_state.dart';
import '../../widgets/common/partner_surface.dart';
import '../local_rpc.dart';
import '../desktop_notes_connection.dart';

Future<void> showDesktopMemory(
  BuildContext context,
  DesktopNotesConnection connection,
  String persona,
  String name,
) => AppCenterDialog.showBuilder<void>(
  context,
  builder: (_) =>
      _MemoryPanel(connection: connection, persona: persona, name: name),
);

class _MemoryPanel extends StatefulWidget {
  const _MemoryPanel({
    required this.connection,
    required this.persona,
    required this.name,
  });
  final DesktopNotesConnection connection;
  final String persona, name;
  @override
  State<_MemoryPanel> createState() => _MemoryPanelState();
}

class _MemoryPanelState extends State<_MemoryPanel> {
  late Future<RpcValues> _data = _read();
  bool _busy = false;
  String? _error;
  Future<RpcValues> _read() =>
      widget.connection.request('memory.read', {'personaId': widget.persona});

  Future<void> _decide(RpcValues item) async {
    if (_busy) return;
    final remove = item['recorded'] == true;
    final yes = await AppConfirmDialog.show(
      context,
      title: remove ? '撤回这条偏好？' : '让${widget.name}记住这句话？',
      content: remove ? '伙伴会停止使用这条偏好。聊天原文仍保留在对话里。' : item['text'] as String,
      confirmLabel: remove ? '撤回偏好' : '记住',
      cancelLabel: '返回',
    );
    if (!mounted || yes != true) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.connection.request(
        remove ? 'memory.retract' : 'memory.keep',
        {
          'personaId': widget.persona,
          'operationId': const Uuid().v4(),
          'expectedVersion': item['revision'] ?? 0,
          if (remove) 'memoryId': item['id'] else 'text': item['text'],
        },
      );
    } catch (_) {
      _error = '这条偏好未能更新，请核对最新内容。';
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _data = _read();
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) => AppCenterDialog(
    title: '相处记忆',
    subtitle: '来自你和${widget.name}的对话，可逐条确认或撤回已记住的偏好。',
    child: FutureBuilder<RpcValues>(
      future: _data,
      builder: (context, snapshot) {
        if (snapshot.connectionState != ConnectionState.done) {
          return const AppLoadingState(message: '正在读取原话…');
        }
        if (snapshot.hasError) {
          return AppButton(
            label: '重新读取',
            onPressed: () {
              setState(() {
                _data = _read();
              });
            },
          );
        }
        final items = (snapshot.requireData['items'] as List).cast<RpcValues>();
        if (items.isEmpty) {
          return const Text('还没有可确认的偏好。聊天时可以告诉伙伴你喜欢的称呼、口味或回答方式。');
        }
        return SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (_error case final error?)
                Text(
                  error,
                  style: TextStyle(color: context.tokenColors.statusError),
                ),
              for (final recorded in [true, false])
                if (items.any((i) => i['recorded'] == recorded))
                  PartnerSection(
                    title: recorded ? '已记住' : '最近说过',
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        for (final item in items.where(
                          (i) => i['recorded'] == recorded,
                        ))
                          Padding(
                            padding: const EdgeInsets.symmetric(
                              vertical: AppSpacing.sm,
                            ),
                            child: Row(
                              children: [
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      SelectableText(
                                        item['text'] as String,
                                        style: Theme.of(context)
                                            .textTheme
                                            .bodyLarge,
                                      ),
                                      const SizedBox(height: AppSpacing.xs),
                                      Text(
                                        DateTime.fromMillisecondsSinceEpoch(
                                          item['at'] as int,
                                        ).toString().substring(0, 16),
                                        style: Theme.of(context)
                                            .textTheme
                                            .bodySmall
                                            ?.copyWith(
                                              color: context
                                                  .tokenColors
                                                  .textSecondary,
                                            ),
                                      ),
                                    ],
                                  ),
                                ),
                                if (!recorded || item['canRetract'] == true)
                                  AppButton(
                                    label: recorded ? '撤回' : '记住',
                                    variant: AppButtonVariant.neutralText,
                                    size: AppButtonSize.small,
                                    onPressed: _busy
                                        ? null
                                        : () => _decide(item),
                                  ),
                              ],
                            ),
                          ),
                      ],
                    ),
                  ),
            ],
          ),
        );
      },
    ),
  );
}

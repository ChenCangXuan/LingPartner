part of 'partner_office.dart';

typedef OfficeData = Map<String, Object?>;
typedef OfficeRequest = Future<OfficeData> Function(OfficeData);

class OfficeProblem implements Exception {
  const OfficeProblem(this.message);
  final String message;
}

String? _toolLabel(Object? provider) => switch (provider) {
  'codex' => 'Codex',
  'agy' => 'Antigravity',
  'dsh' => 'DSH',
  String name when name.trim().isNotEmpty => name,
  _ => null,
};

String _notice(Object e) => e is OfficeProblem
    ? e.message
    : e is PartnerLinkRefusal
    ? e.message
    : '暂时无法核实电脑上的结果，请检查连接。';

Future<PartnerWorkPreview> _phonePreview([String? session]) async {
  final context = await PartnerLinkRuntime.accountProvider();
  if (context == null) {
    throw const OfficeProblem('还没连接电脑。');
  }
  final service = PartnerLinkRuntime.service;
  final current = await service.current(
    account: context.account,
    origin: context.origin,
  );
  if (current == null) {
    throw const OfficeProblem('还没连接电脑。');
  }
  if (session != null && current.sessionId != session) {
    throw const OfficeProblem('配对已变化，请重新打开工作区。');
  }
  if (!current.scopes.containsAll(PartnerLinkScopes.all)) {
    throw const OfficeProblem('已有连接仅支持部分操作，请用新版电脑重新配对。');
  }
  return PartnerWorkPreview(
    service,
    current,
    accountProvider: PartnerLinkRuntime.presenceProvider,
  );
}

Future<OfficeData> _call(OfficeRequest request, OfficeData data) async {
  final result = await request(data);
  if (result['error'] case final String message) {
    throw OfficeProblem(message);
  }
  return result;
}

Future<void> openPhoneOfficeTools(
  BuildContext context,
  VoidCallback onPair,
) async {
  try {
    final preview = await _phonePreview();
    if (!context.mounted) return;
    await showOfficeToolManager(
      context,
      request: (params) => PartnerOfficeReads.request(
        preview,
        const PartnerLinkTcpTransportConnector(),
        params,
      ),
    );
  } catch (e) {
    if (context.mounted) {
      final pair = await AppCenterDialog.showBuilder<bool>(
        context,
        builder: (dialog) => AppCenterDialog(
          title: '执行工具',
          actions: AppButton(
            label: '电脑与配对',
            onPressed: () => Navigator.pop(dialog, true),
          ),
          child: Text(_notice(e)),
        ),
      );
      if (pair == true && context.mounted) onPair();
    }
  }
}

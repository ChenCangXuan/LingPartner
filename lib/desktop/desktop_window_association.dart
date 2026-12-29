part of 'desktop_window.dart';

extension _DesktopWindowAssociation on _PartnerWindowState {
  Future<void> _openWorkConversation(RpcValues link, String title) async {
    if (_openingWorkConversation || !_showWork || !_ready) return;
    _openingWorkConversation = true;
    final office = widget.live?.office;
    try {
      final opened = await _localSessions.openFromWork(context, link, title);
      if (!opened || !mounted) return;
      if (_showWork && _ready && identical(widget.live?.office, office)) {
        _navigate(DesktopSection.execution);
      }
      if (_section != DesktopSection.execution) {
        await _localSessions.discardPending();
      }
    } on Object {
      if (mounted && _showWork) {
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(
          const SnackBar(content: Text('无法核对原会话。请在执行来源检查原目录、模型和最近进度。')),
        );
      }
    } finally {
      _openingWorkConversation = false;
    }
  }
}

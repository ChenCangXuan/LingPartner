part of 'remote_workbench_controller.dart';

/// 发送回执上的动作：未决发送只核对结果，不盲目重发。
extension RemoteWorkbenchSendReceiptActions on RemoteWorkbenchController {
  void retrySendReceipt() {
    final RemoteFailureReceipt? receipt = _receipts[RemoteFailureSlot.send];
    final String? actionId = receipt?.actionId;
    if (actionId != null && actionId.isNotEmpty) {
      unawaited(composer.recheckSend(actionId));
      return;
    }
    retryStream();
  }
}

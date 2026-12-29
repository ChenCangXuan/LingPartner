part of '../remote_workbench_page.dart';

extension _WorkbenchNetworkDetails on _RemoteWorkbenchPageState {
  void _openNetworkDetails() {
    final controller = _controller;
    final gw = controller.gateway;
    final budget = controller.budget;
    final livePort = gw is DshRemoteWorkbenchGateway ? gw.port : null;
    final originRoute = ModalRoute.of(context);
    bool ownerCurrent() =>
        mounted && originRoute?.isActive == true &&
        identical(_controller, controller) && identical(controller.gateway, gw) &&
        (livePort == null || widget.gateway != null || identical(_currentPort, livePort));

    RemoteNetworkDetailsLink probe() => livePort != null
        ? RemoteNetworkDetailsLink.fromPort(livePort)
        : RemoteNetworkDetailsLink(
            owner: gw!,
            hostId: gw.activeHostId,
            client: gw.isConnected ? gw : null,
            session: null,
            generation: budget?.streamGeneration,
            phase: gw.linkState,
            connected: gw.isConnected,
          );

    RemoteNetworkStatus? initial;
    final client = livePort?.client;
    if (livePort != null && client != null && probe().live) {
      // This reads that client's existing session snapshot; it does not inspect
      // the network or borrow the controller cache from a previous connection.
      final helper = RemoteRelayBackend(serverUrl: livePort.settings.serverUrl);
      initial = helper.networkOf(client);
      unawaited(helper.close());
    } else if (livePort == null && gw != null) {
      initial = controller.networkStatus;
    }
    unawaited(
      showRemoteNetworkDetailsSheet(
        context,
        hostLabel: controller.currentHostLabel(),
        linkState: gw?.linkState ?? controller.linkState,
        rawPath: livePort == null
            ? gw?.transportPath ?? controller.transportPath
            : probe().currentPath,
        records: gw?.diagnosticRecords ?? const <RemoteLogRecord>[],
        initialStatus: initial,
        generation: budget?.streamGeneration,
        streamBudget: formatStreamBudget(
          leased: budget?.leasedStreamCount,
          ceiling: StreamLeaseLedger.kHostStreamCeiling,
        ),
        lastFailure: controller.receipts[RemoteFailureSlot.stream]?.text,
        source: gw == null ? null : RemoteNetworkDetailsSource(
          owner: livePort ?? gw,
          probe: probe,
          isCurrent: ownerCurrent,
          ownerChanges: widget.gateway == null && widget.portProvider == null
              ? AppRuntimeContainer.instance.remoteSessionPortNotifier : null,
          states: gw.linkStates,
          confirmations: livePort == null ? null : RemoteNetworkDetailsLink.transitions(livePort),
          read: gw.inspectNetwork,
          onRead: (next) {
            if (ownerCurrent()) controller.updateNetworkStatus(next);
          },
          reconnect: (request) async {
            if (request.tryCarrier(gw.reconnectLink)) return true;
            if (gw.isConnected) return false;
            if (livePort != null) {
              return request.connectPort(livePort, hostLabel: controller.currentHostLabel());
            }
            return request.connectKnown(gw.connectConfiguredHost);
          },
        ),
      ),
    );
  }
}

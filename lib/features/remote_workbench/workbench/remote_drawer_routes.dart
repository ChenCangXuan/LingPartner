part of '../remote_workbench_page.dart';

extension _RemoteDrawerRoutes on _RemoteWorkbenchPageState {
  Future<void> _openHostSwitcher() async {
    final RemoteWorkbenchGateway? gw = _controller.gateway;
    if (gw == null) {
      await _openConnectionPage();
      return;
    }
    List<RemoteHost> hosts = _controller.hosts;
    if (hosts.isEmpty) {
      hosts = await gw.listHosts().catchError(
        (Object _) => const <RemoteHost>[],
      );
      if (mounted && identical(_controller.gateway, gw)) {
        _controller.updateHosts(hosts);
      }
    }
    if (!mounted || !identical(_controller.gateway, gw)) return;
    if (hosts.isEmpty) {
      await _openConnectionPage();
      return;
    }
    await showRemoteHostSwitcherSheet(
      context,
      hosts: hosts,
      activeHostId: gw.activeHostId,
      onSelectHost: (RemoteHost host) =>
          unawaited(_controller.switchHost(host)),
      onOpenConnectionPage: () => unawaited(_openConnectionPage()),
    );
  }

  Future<void> _openSearchPage() async {
    final controller = _controller;
    final RemoteWorkbenchGateway? gw = controller.gateway;
    if (gw == null) {
      await _openConnectionPage();
      return;
    }
    final RemoteDrawerSource? source = controller.currentDrawerSource;
    final previous = _searchAccess;
    final RemoteSearchAccess access =
        source != null && previous?.source == source
        ? previous!.access
        : RemoteSearchAccess();
    if (source != null) _searchAccess = (source: source, access: access);
    bool current() =>
        mounted &&
        source != null &&
        identical(controller, _controller) &&
        identical(_searchAccess?.access, access) &&
        source == controller.currentDrawerSource;
    final List<RemoteSessionSummary> seed =
        current() && access.allowsInitialSeed
        ? controller.drawer.entries
        : const <RemoteSessionSummary>[];
    final picked = await Navigator.of(context)
        .push<({String id, int generation})>(
          MaterialPageRoute<({String id, int generation})>(
            builder: (BuildContext ctx) => ListenableBuilder(
              listenable: controller,
              builder: (context, child) => RemoteSearchPage(
                gateway: gw,
                localSessions: current() && access.allowsInitialSeed
                    ? seed
                    : const <RemoteSessionSummary>[],
                isCurrentTarget: current,
                access: access,
                onSelectSession: (String sessionId) {
                  final int generation = access.generation;
                  if (current() && access.allowsSelection(generation)) {
                    Navigator.of(ctx)
                        .pop((id: sessionId, generation: generation));
                  }
                },
              ),
            ),
          ),
        );
    if (picked == null ||
        !current() ||
        !access.allowsSelection(picked.generation)) {
      return;
    }
    await controller.openSession(picked.id);
  }
}

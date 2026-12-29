/// A directory read belongs to one concrete, authorized connection.
library;

import 'package:dsh_client/dsh_client.dart' show DshHttpException;

import '../../../remote/host_link.dart';
import '../gateway/remote_workbench_gateway.dart';
import '../models/remote_session_models.dart' show RemoteDrawerSnapshot;

typedef RemoteDrawerSource = ({
  RemoteWorkbenchGateway gateway,
  String hostId,
  int? generation,
  String? accountScope,
  Object? client,
});

/// A connection-backed drawer must verify the current account and client.
/// A null result means access was lost and must never use the fallback below.
abstract interface class RemoteDrawerConnection {
  RemoteDrawerSource? get drawerSource;
}

/// Null is unknown, disconnected, or no longer authorized. In particular,
/// a configured/default computer name on its own is never a directory source.
RemoteDrawerSource? remoteDrawerSource(RemoteWorkbenchGateway? gateway) {
  if (gateway == null || !gateway.isConnected) return null;
  if (gateway is RemoteDrawerConnection) {
    return (gateway as RemoteDrawerConnection).drawerSource;
  }
  String? host;
  try {
    host = gateway.connectedHostId;
  } on NoSuchMethodError {
    // Older injected adapters only implemented activeHostId. An explicit null
    // from a real adapter never falls back to configuration.
    host = gateway.activeHostId;
  }
  final String? id = host?.trim();
  if (id == null || id.isEmpty) return null;
  return (
    gateway: gateway,
    hostId: id,
    generation: gateway is RemoteStreamBudgetGateway
        ? (gateway as RemoteStreamBudgetGateway).streamGeneration
        : null,
    accountScope: null,
    client: null,
  );
}

bool remoteDrawerAuthorizationLost(Object? error) {
  if (error is DshHttpException && (error.isUnauthorized || error.isForbidden)) {
    return true;
  }
  if (error is HostLinkError &&
      (error.kind == HostLinkErrorKind.authRequired ||
          error.kind == HostLinkErrorKind.identityMismatch)) {
    return true;
  }
  final code = hostErrorCodeOf(error);
  if (code?.split('/') case ['gateway', 'unauthorized' || 'forbidden']) {
    return true;
  }
  return switch (code) {
    'ACCOUNT_AUTH_REQUIRED' ||
    'TOKEN_EXPIRED' ||
    'DEVICE_REVOKED' ||
    'DEVICE_NOT_FOUND' ||
    'PEER_IDENTITY_MISMATCH' ||
    'HOST_NOT_TRUSTED' ||
    'MEMBERSHIP_REQUIRED' ||
    'CONNECTION_REJECTED' ||
    'UNAUTHORIZED' ||
    'PERMISSION_DENIED' ||
    'FORBIDDEN' => true,
    _ => false,
  };
}

/// A user retry bypasses a still-fresh directory cache; silent refresh keeps
/// its existing cache and single-flight policy.
abstract interface class RemoteDrawerRefreshGateway {
  Future<RemoteDrawerSnapshot> refreshDrawerSnapshot();
}

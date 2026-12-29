/// 伙伴派活与追问请求 ID 前缀锁定（统一强制 `dshp:partner:<assignmentId>:`）。
library;

/// 伙伴 RPC 请求 ID 固定前缀（与桌面端 `concurrency_guard` 归因口径对齐）。
const String kLockedPartnerRpcPrefix = 'dshp:partner:';

/// 将任意派活请求 ID 强制规范化为 `dshp:partner:<assignmentId>:<suffix>`。
String enforcePartnerRequestId({
  required String assignmentId,
  required String rawRequestId,
  String rpcPrefix = kLockedPartnerRpcPrefix,
}) {
  final String requiredPrefix = '$rpcPrefix$assignmentId:';
  final String trimmed = rawRequestId.trim();
  if (trimmed.startsWith(requiredPrefix) &&
      trimmed.length > requiredPrefix.length) {
    return trimmed;
  }
  final String stripped = trimmed.startsWith(rpcPrefix)
      ? trimmed.substring(rpcPrefix.length)
      : trimmed;
  final String suffix = stripped.isEmpty ? '0' : stripped;
  return '$requiredPrefix$suffix';
}

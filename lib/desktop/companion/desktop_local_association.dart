part of 'desktop_local_resume.dart';

// A bookmark only retains the opaque native thread and source identity. The
// original folder name, account, messages and grants stay out of the work DB.
String _proof(DesktopResumeOrigin origin, DesktopWorkspaceGrantRecord root) =>
    sha256
        .convert(
          utf8.encode(
            jsonEncode([
              origin.fingerprint,
              origin.account,
              root.identityDigest,
            ]),
          ),
        )
        .toString();

extension DesktopLocalAssociations on DesktopLocalSessions {
  Future<void> discardPending() => _release();

  Future<bool> openFromWork(
    BuildContext context,
    RpcValues link,
    String title,
  ) async {
    final id = link['sessionId'] as String;
    if (_closed ||
        link['provider'] != 'codex' ||
        link['localOrigin'] is! String) {
      throw const WorkToolFailure('无法核对原会话。');
    }
    if (!runtime.canReviewLocal(id)) await runtime.inspect();
    if (_closed || !context.mounted) return false;
    final session = await _review(context, id, linked: link, workTitle: title);
    if (session == null) return false;
    if (!context.mounted || _closed) {
      await _release();
      return false;
    }
    _fromWork = id;
    return true;
  }
}

Future<String?> _chooseAssociation(
  BuildContext context,
  DesktopWorkCall request,
  _OpenSession session,
) async {
  void check() {
    if (!session.origin.current() ||
        !session.port.connected ||
        session.port.running ||
        session.port.requests.isNotEmpty ||
        session.port.sessionId != session.origin.id) {
      throw const WorkToolFailure('请在原会话处理完当前请求后再关联。');
    }
  }

  check();
  final items = <DesktopWorkCandidate>[];
  int? revision;
  var cursor = 0;
  do {
    final page = await request('assignment.choices', {'cursor': cursor});
    if (!context.mounted) return null;
    revision ??= page['revision'] as int;
    if (revision != page['revision']) throw LocalRpcError.conflict;
    for (final item in (page['items'] as List).cast<RpcValues>()) {
      items.add((
        id: item['workId'] as String,
        title: item['title'] as String,
        version: item['version'] as int,
        revision: item['rev'] as int,
        workspace: item['workspaceName'] as String?,
      ));
    }
    final next = page['cursor'];
    if (next == null) break;
    if (next is! int || next <= cursor) throw LocalRpcError.invalidResult;
    cursor = next;
  } while (context.mounted);
  if (!context.mounted) return null;
  check();
  final chosen = await chooseWorkAssociation(
    context,
    conversation: session.title,
    items: items,
  );
  if (chosen == null || !context.mounted) return null;
  final inspected = await FileSystemWorkspaceBackend().inspectRoot(
    session.root.path,
  );
  if (!context.mounted) return null;
  if (inspected.identityDigest != session.root.identityDigest ||
      !path.equals(inspected.canonicalPath, session.root.path)) {
    throw const WorkToolFailure('原目录已变化，请重新核对。');
  }
  check();
  final op = const Uuid().v4();
  final ack = await request('tools.bind', {
    'operationId': op,
    'workId': chosen.id,
    'expectedVersion': chosen.version,
    'provider': 'codex',
    'sourceId': localCodexSourceId(session.root),
    'sessionId': session.origin.id,
    'localOrigin': _proof(session.origin, session.root),
  });
  if (ack['receiptId'] != op ||
      ack['operationId'] != op ||
      ack['version'] != chosen.version ||
      ack['linkId'] is! String) {
    throw LocalRpcError.invalidResult;
  }
  return chosen.title;
}

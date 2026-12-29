part of 'router_loop.dart';

/// Selects one of the turn's prepared message views for a single model call.
/// Both list objects stay stable across transport retries in the same scope.
final class _RouterRequestScope {
  _RouterRequestScope(this._turn, this._prepared) : selected = _prepared;

  final RouterTurn _turn;
  final List<ModelMessage> _prepared;
  List<ModelMessage>? _ownMessages;

  // The last view selected for dispatch is also the one recorded by WireTap.
  List<ModelMessage> selected;

  bool get hasSharedView =>
      _turn.systemPromptWithoutSharedPortrait != null ||
      _turn.userTextWithoutSharedRelations != null;

  List<ModelMessage> select() {
    if (!hasSharedView || _turn.allowsSharedUserBackground?.call() != false) {
      return selected = _prepared;
    }
    if (_ownMessages case final existing?) return selected = existing;
    final List<ModelMessage> scoped = List<ModelMessage>.of(_prepared);
    if (_turn.systemPromptWithoutSharedPortrait case final read?) {
      scoped[0] = ModelMessage.system(read());
    }
    if (_turn.userTextWithoutSharedRelations case final read?) {
      final String scopedUserText = read();
      scoped[1 + _turn.historyMessages.length] = ModelMessage.user(
        scopedUserText,
        parts: _turn.userContentParts.isEmpty
            ? const <ModelContentPart>[]
            : <ModelContentPart>[
                if (scopedUserText.isNotEmpty)
                  ModelContentPart.text(scopedUserText),
                ..._turn.userContentParts,
              ],
      );
    }
    _ownMessages = scoped;
    return selected = scoped;
  }
}

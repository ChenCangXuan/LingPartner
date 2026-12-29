part of 'dsh_execution_port.dart';

extension DshExecutionPortSubscription on DshExecutionPort {
  /// Follows one session without surviving a disconnect or revocation.
  Stream<DshExecutionEvent> follow(
    String sessionId, {
    DshExecutionCapability capability = DshExecutionCapability.readOnly,
  }) {
    if (!source.isCurrent) {
      return Stream.error(_liveError());
    }
    if (!source.authorization.canFollow) {
      return Stream.error(_forbidden('follow'));
    }
    _requireSessionId(sessionId);
    if (!knowsSession(sessionId)) {
      return Stream.error(_outOfScope());
    }
    if (capability == DshExecutionCapability.answer) {
      return Stream.error(_answerConfirmationUnsupported());
    }
    if (capability == DshExecutionCapability.control && !canContinue) {
      return Stream.error(_forbidden('follow-control'));
    }
    return _follow(sessionId);
  }

  Stream<DshExecutionEvent> _follow(String sessionId) {
    late final StreamController<DshExecutionEvent> controller;
    StreamSubscription<DshEvent>? subscription;
    StreamSubscription<void>? revocation;
    SessionFollowEpoch? epoch;
    final tracked = <String, _TrackedRequest>{};
    var ready = false;
    var stopped = false;

    Future<void> stop({Object? error, StackTrace? stackTrace}) async {
      if (stopped) return;
      stopped = true;
      epoch?.retire();
      if (error != null && !controller.isClosed && controller.hasListener) {
        controller.addError(error, stackTrace);
      }
      await subscription?.cancel();
      await revocation?.cancel();
      if (!controller.isClosed) await controller.close();
    }

    void add(DshExecutionEvent event) {
      if (!stopped && !controller.isClosed) controller.add(event);
    }

    void terminate(Object error, [StackTrace? stackTrace]) {
      if (!stopped) unawaited(stop(error: error, stackTrace: stackTrace));
    }

    void conflict(String eventId, _ActualPending? pending, String message) {
      final existing = tracked[eventId];
      if (existing?.state == _RequestState.poisoned) return;
      if (existing?.state == _RequestState.open) {
        add(DshExecutionEvent.requestClosed(eventId: eventId));
      }
      tracked[eventId] = _TrackedRequest(
        state: _RequestState.poisoned,
        kind: pending?.kind ?? existing?.kind,
        fingerprint: pending?.fingerprint ?? existing?.fingerprint,
      );
      add(
        DshExecutionEvent.failed(
          code: pending == null
              ? 'pending-request-stale'
              : 'pending-request-conflict',
          message: message,
        ),
      );
    }

    _ActualPending? actualApproval(String eventId) {
      final pending = _actualPending(sessionId)[eventId];
      if (pending == null || pending.kind != DshPendingRequestKind.approval) {
        return null;
      }
      return pending;
    }

    _ActualPending? actualQuestion(String eventId) {
      final pending = _actualPending(sessionId)[eventId];
      if (pending == null || pending.kind != DshPendingRequestKind.question) {
        return null;
      }
      return pending;
    }

    void announceApproval(_ActualPending pending) {
      final request = pending.approval!;
      add(DshExecutionEvent.approval(request: request, canAnswer: false));
    }

    void announceQuestion(_ActualPending pending) {
      final request = pending.question!;
      add(DshExecutionEvent.question(request: request, canAnswer: false));
    }

    void reconcileSnapshot(
      SessionSnapshotEvent event,
      SessionFollowEpoch? followEpoch,
    ) {
      if (!source.isCurrent) {
        terminate(_liveError());
        return;
      }
      final actual = _actualPending(sessionId);
      for (final entry in tracked.entries) {
        if (entry.value.state == _RequestState.open &&
            !actual.containsKey(entry.key)) {
          entry.value.state = _RequestState.closed;
          add(DshExecutionEvent.requestClosed(eventId: entry.key));
        }
      }

      final toAnnounce = <String, _ActualPending>{};
      for (final entry in actual.entries) {
        final eventId = entry.key;
        final pending = entry.value;
        final existing = tracked[eventId];
        if (existing == null) {
          tracked[eventId] = _TrackedRequest(
            state: _RequestState.pending,
            kind: pending.kind,
            fingerprint: pending.fingerprint,
          );
          toAnnounce[eventId] = pending;
          continue;
        }
        if (existing.state == _RequestState.poisoned) continue;
        if (existing.state == _RequestState.closed) {
          conflict(eventId, pending, 'A closed request id was reused.');
          continue;
        }
        if (existing.kind != pending.kind ||
            existing.fingerprint != pending.fingerprint) {
          conflict(eventId, pending, 'A pending request identity changed.');
          continue;
        }
        if (existing.state == _RequestState.pending) {
          toAnnounce[eventId] = pending;
        }
      }

      final pendingApprovals = <ApprovalRequest>[];
      final pendingQuestions = <UserQuestionRequest>[];
      for (final entry in actual.entries) {
        final state = tracked[entry.key]?.state;
        if (state != _RequestState.pending && state != _RequestState.open) {
          continue;
        }
        final pending = entry.value;
        if (pending.approval case final request?) {
          pendingApprovals.add(request);
        } else if (pending.question case final request?) {
          pendingQuestions.add(request);
        }
      }

      if (stopped) return;
      if (!source.isCurrent) {
        terminate(_liveError());
        return;
      }
      epoch = followEpoch ?? epoch;
      ready = true;
      add(
        DshExecutionEvent.snapshot(
          sessionId: sessionId,
          cursor: event.cursor,
          hasMore: event.hasMore,
          events: event.events,
          running: event.projections.values['running'] == true,
          currentTurn: _currentTurn(event),
          pendingApprovals: List<ApprovalRequest>.unmodifiable(
            pendingApprovals,
          ),
          pendingQuestions: List<UserQuestionRequest>.unmodifiable(
            pendingQuestions,
          ),
          source: source,
        ),
      );
      for (final entry in toAnnounce.entries) {
        final entryTracked = tracked[entry.key];
        if (entryTracked == null ||
            entryTracked.state != _RequestState.pending ||
            !source.isCurrent) {
          continue;
        }
        entryTracked.state = _RequestState.open;
        if (entry.value.approval != null) {
          announceApproval(entry.value);
        } else {
          announceQuestion(entry.value);
        }
      }
    }

    void handleEvent(DshEvent event) {
      if (stopped) return;
      if (event is ConnectionStateEvent &&
          event.state != DshConnectionState.connected) {
        ready = false;
        add(
          DshExecutionEvent.disconnected(
            reason: _connectionReason(event.state),
          ),
        );
        terminate(_unavailable());
        return;
      }
      if (!source.isCurrent) {
        terminate(_liveError());
        return;
      }
      if (event is SessionSyncEvent) {
        if (ready) {
          ready = false;
          add(
            const DshExecutionEvent.disconnected(reason: 'snapshot-required'),
          );
        }
        epoch = event.epoch;
        return;
      }
      if (event is SessionSnapshotEvent) {
        final workspace = _workspace;
        if (event.sessionId != sessionId ||
            (event.header.id.isNotEmpty && event.header.id != sessionId) ||
            event.header.origin == 'subagent' ||
            (workspace != null &&
                (event.header.id != sessionId ||
                    event.header.cwd != workspace.path ||
                    (event.header.parentSession ?? '').isNotEmpty))) {
          terminate(_outOfScope());
          return;
        }
        if (event.followEpoch != null && !event.followEpoch!.isCurrent) {
          return;
        }
        if (!source.isCurrent) {
          terminate(_liveError());
          return;
        }
        reconcileSnapshot(event, event.followEpoch);
        return;
      }
      if (!ready || epoch?.isCurrent == false) return;
      switch (event) {
        case UserMessageEvent()
            when event.isHumanPrompt && !event.isSurfaceReplacement:
          add(DshExecutionMessage(source, sessionId, event));
        case AssistantMessageEvent() when !event.isSurfaceReplacement:
          add(DshExecutionMessage(source, sessionId, event));
        case TurnStartedEvent() when !event.isSurfaceReplacement:
          add(DshExecutionEvent.turnStarted(turn: event.turn, seq: event.seq));
        case TurnEndedEvent() when !event.isSurfaceReplacement:
          add(
            DshExecutionEvent.turnEnded(
              turn: event.turn,
              seq: event.seq,
              reason: event.reason.kind,
            ),
          );
        case SessionStatusEvent() when event.sessionId == sessionId:
          add(DshExecutionEvent.status(running: event.running));
        case ApprovalRequestedEvent(:final request)
            when request.sessionId == sessionId:
          final currentApproval = actualApproval(request.eventId);
          final incomingApproval = _ActualPending.approval(request);
          if (currentApproval == null ||
              currentApproval.fingerprint != incomingApproval.fingerprint) {
            conflict(
              request.eventId,
              currentApproval,
              'The approval is no longer the current pending request.',
            );
            return;
          }
          final existingApproval = tracked[request.eventId];
          if (existingApproval == null) {
            tracked[request.eventId] = _TrackedRequest(
              state: _RequestState.open,
              kind: currentApproval.kind,
              fingerprint: currentApproval.fingerprint,
            );
            announceApproval(currentApproval);
          } else if (existingApproval.state == _RequestState.poisoned) {
            return;
          } else if (existingApproval.state == _RequestState.closed) {
            conflict(
              request.eventId,
              currentApproval,
              'A closed approval id was replayed.',
            );
          } else if (existingApproval.kind != currentApproval.kind ||
              existingApproval.fingerprint != currentApproval.fingerprint) {
            conflict(
              request.eventId,
              currentApproval,
              'The approval identity changed.',
            );
          }
        case UserQuestionRequestedEvent(:final request)
            when request.sessionId == sessionId:
          final currentQuestion = actualQuestion(request.eventId);
          final incomingQuestion = _ActualPending.question(request);
          if (currentQuestion == null ||
              currentQuestion.fingerprint != incomingQuestion.fingerprint) {
            conflict(
              request.eventId,
              currentQuestion,
              'The question is no longer the current pending request.',
            );
            return;
          }
          final existingQuestion = tracked[request.eventId];
          if (existingQuestion == null) {
            tracked[request.eventId] = _TrackedRequest(
              state: _RequestState.open,
              kind: currentQuestion.kind,
              fingerprint: currentQuestion.fingerprint,
            );
            announceQuestion(currentQuestion);
          } else if (existingQuestion.state == _RequestState.poisoned) {
            return;
          } else if (existingQuestion.state == _RequestState.closed) {
            conflict(
              request.eventId,
              currentQuestion,
              'A closed question id was replayed.',
            );
          } else if (existingQuestion.kind != currentQuestion.kind ||
              existingQuestion.fingerprint != currentQuestion.fingerprint) {
            conflict(
              request.eventId,
              currentQuestion,
              'The question identity changed.',
            );
          }
        case HostRequestCancelledEvent(:final eventId):
          final actual = _actualPending(sessionId)[eventId];
          final existing = tracked[eventId];
          if (actual != null) {
            if (existing == null) {
              conflict(eventId, actual, 'A cancelled request id was reused.');
            } else if (existing.state == _RequestState.pending ||
                existing.state == _RequestState.open) {
              if (existing.kind != actual.kind ||
                  existing.fingerprint != actual.fingerprint) {
                conflict(
                  eventId,
                  actual,
                  'A pending request was replaced before cancellation.',
                );
              }
            }
            return;
          }
          if (existing == null) {
            tracked[eventId] = _TrackedRequest(state: _RequestState.closed);
            return;
          }
          if (existing.state == _RequestState.open) {
            existing.state = _RequestState.closed;
            add(DshExecutionEvent.requestClosed(eventId: eventId));
          } else if (existing.state == _RequestState.pending) {
            existing.state = _RequestState.closed;
          }
        case SessionErrorEvent() when event.sessionId == sessionId:
          add(
            const DshExecutionEvent.failed(
              code: 'session-error',
              message: 'The host reported a session error.',
            ),
          );
        default:
          break;
      }
    }

    Future<void> open() async {
      try {
        await _requireWriterSession(sessionId);
        if (stopped) return;
        if (!source.isCurrent) throw _liveError();
        revocation = source.revocations.listen((_) => terminate(_liveError()));
        if (!source.isCurrent) throw _liveError();
        subscription = _client
            .watch(
              sessionId,
              options: WatchOptions(
                assistantStream: false,
                activate: false,
                includeHostEvents: true,
                includeConnectionEvents: true,
                includeSyncEvents: true,
                hostRequestGrace: Duration(seconds: 3),
              ),
            )
            .listen(
              handleEvent,
              onError: (Object error, StackTrace stackTrace) {
                terminate(_mapError(error), stackTrace);
              },
              onDone: () {
                if (!stopped) {
                  terminate(source.isCurrent ? _unavailable() : _liveError());
                }
              },
            );
      } on DshExecutionException catch (error, stackTrace) {
        terminate(error, stackTrace);
      } on Object catch (error, stackTrace) {
        terminate(_mapError(error), stackTrace);
      }
    }

    controller = StreamController<DshExecutionEvent>(
      onListen: () => unawaited(open()),
      onCancel: () => stop(),
    );
    return controller.stream;
  }
}

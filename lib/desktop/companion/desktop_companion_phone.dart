part of 'desktop_companion_host.dart';

extension DesktopPhoneConnection on DesktopCompanionHost {
  Future<RpcValues> _phoneSummary(
    LocalRpcIdentity caller,
    RpcValues item,
  ) async {
    final id = item['workId'] as String;
    final detail = await _runs.work.handle(caller, 'work.read', {'workId': id});
    final link = await _assignment.describe(id);
    if (link['version'] != item['version'] ||
        detail['version'] != item['version']) {
      throw LocalRpcError.conflict;
    }
    return {
      ...item,
      'shareTitle': _phoneTitle(detail),
      'projectId': link['workspaceId'],
      'projectName': link['workspaceName'],
      'leadId': link['leadId'],
      'leadName': link['leadName'],
    };
  }

  String _phoneTitle(RpcValues current) {
    final raw = current['text'] as String? ?? '';
    final first = raw.split('\n').first.trim();
    if (!raw.contains('\n') || first.length > 48) {
      return '电脑交办';
    }
    return workDisplayLabel(first, max: 48) ?? '电脑交办';
  }


  DesktopPhoneActions connectPhone(
    PartnerWorkPreview preview,
    LocalRpcIdentity identity,
    DesktopLeads leads, {
    DesktopAccount? hostAccount,
  }) {
    _phone?.close();
    late final DesktopPhoneActions inbox;
    final replica = PersonalReplica(
      documents: PersonalDocuments(
        leads.database,
        MemoryPathJail(
          personasRoot: _storage.root.folder('personas').path,
          allowedPersonaKeys: PartnerPersonaKeys.productionPersonas.toSet(),
        ),
        _storage.root.folder('user').path,
      ),
      partner: leads.database,
      tasks: _tasks.replicaDatabase,
      records: _notes.database,
      device: preview.credential.localDeviceId,
      session: preview.credential.sessionId,
    );
    final pairing = desktopTodoPairingKey(
      preview.credential.sessionId,
      preview.credential.peerDeviceId,
    );
    Future<void> verifyTodo() async {
      if (identity.channel != _storage.channel ||
          preview.credential.channel != _storage.channel.name ||
          inbox.closed ||
          !identical(inbox, _phone) ||
          _runs.work.pausedNewWork) {
        throw LocalRpcError.denied;
      }
      await PartnerDeviceExchange(preview).todoAccess();
    }

    return _phone = inbox = DesktopPhoneActions(
      runs: _runs,
      results: DesktopResultOutbox(
        preview,
        privateRoot: _storage.managedFile('index', const [
          'result-offers',
        ]).parent,
        revalidate: (id, origin, names) async {
          if (inbox.closed ||
              _phone != inbox ||
              identity.channel != _storage.channel ||
              preview.credential.channel != identity.channel.name) {
            return false;
          }
          final latest = await _runs.work.handle(identity, 'work.read', {
            'workId': id,
          });
          if (latest['found'] != true ||
              latest['stage'] != 'done' ||
              latest['version'] != origin.version ||
              latest['rev'] != origin.rev) {
            return false;
          }
          final files = await _runs.delivery.results(id);
          return names.entries.every(
            (entry) => files.any(
              (f) => f.name == entry.value && f.file.path == entry.key,
            ),
          );
        },
      ),
      peer: DesktopPeer(
        preview: preview,
        owner: identity,
        office: (params, recheck) => _storage.write(() async {
          if (params['action'] == 'localDsh' ||
              (params['action'] == 'configureTools' &&
                  params['provider'] == 'dsh' && params.containsKey('enabled'))) {
            throw LocalRpcError.forbidden;
          }
          if (params['action'] == 'syncData') {
            // 全部本人授权、同一连接和安装身份。历史同步不进入模型或执行器。
            Future<void> check() async {
              if (inbox.closed ||
                  !identical(inbox, _phone) ||
                  identity.channel != _storage.channel ||
                  preview.credential.channel != _storage.channel.name ||
                  _partners.values.any((p) => p.chat.busy)) {
                throw LocalRpcError.unavailable;
              }
              await recheck();
            }

            final response = await replica.respond(params, check);
            final changes = params['changes'] as ReplicaData;
            if (['tasks', 'notes'].any(
              (name) =>
                  ((changes[name] as ReplicaData)['page']
                      as ReplicaData)['body'] !=
                  '',
            )) {
              _phoneTasks++;
            }
            final office = _office.sessions.db;
            return {
              ...response,
              'officeVersion': office
                  .select('SELECT total_changes() AS revision')
                  .single['revision']
                  .toString(),
            };
          }
          if (params['action'] == 'discussion') {
            Future<void> guard() async {
              if (inbox.closed ||
                  !identical(_phone, inbox) ||
                  identity.channel != _storage.channel) {
                throw LocalRpcError.denied;
              }
              await PartnerDeviceExchange(preview).verifyOfficeGrant();
            }

            await recheck();
            await guard();
            final result = await _discussion.handle(
              identity,
              'discussion.groups',
              {'request': params['request']},
              guard: guard,
            );
            await guard();
            return result;
          }
          if (params['action'] == 'flowSync') {
            await recheck();
            final pair = inbox.flowPair;
            if (pair == null || !identical(_phone, inbox)) {
              throw LocalRpcError.denied;
            }
            return DesktopFlowMailbox(_office.sessions.db).phone(pair, params);
          }
          return const {
                'board',
                'boardRead',
                'boardPause',
                'boardResume',
              }.contains(params['action'])
              ? inbox.ownerWork(
                  params,
                  recheck,
                  (row) => _phoneSummary(identity, row),
                )
              : _office.handle(
                  params,
                  recheck,
                  continued: () async {
                    if (inbox.closed ||
                        !identical(inbox, _phone) ||
                        identity.channel != _storage.channel) {
                      throw LocalRpcError.denied;
                    }
                    await PartnerDeviceExchange(preview).verifyOfficeGrant();
                  },
                );
        }),
        enroll: hostAccount == null
            ? null
            : DesktopPhoneEnrollment(hostAccount, preview.credential).call,
        todo: (method, params, recheck) {
          // 仅限本人设置、状态、预告、暂停和改稿。手机不能确认或触发到期提交。
          if (!const {
                'companion.todoSettings',
                'companion.setTodoSettings',
                'companion.todoStatus',
                'companion.reviseTodo',
              }.contains(method) &&
              !(method == 'companion.todoTimer' &&
                  const {'previewed', 'pause'}.contains(params['action']))) {
            throw LocalRpcError.forbidden;
          }
          final partner =
              _partners[params['personaId'] ?? PartnerPersonaKeys.dafeiyu];
          if (partner == null ||
              preview.credential.channel != identity.channel.name) {
            throw LocalRpcError.denied;
          }
          final fields = Map<String, Object?>.of(params);
          if (fields.containsKey('personaId')) fields.remove('personaId');
          final message = fields.remove(desktopTodoMessageField);
          final utterance = fields.remove(desktopTodoUtteranceField);
          if ((message != null && message is! String) ||
              (utterance != null && utterance is! String)) {
            throw LocalRpcError.invalidParams;
          }
          return _storage.write(
            () => _todoCommand(
              identity,
              partner.plans,
              method,
              fields,
              todoAccess: DesktopTodoAccess(
                pairing: pairing,
                messageId: message as String?,
                utteranceId: utterance as String?,
              ),
              recheck: () async {
                await recheck();
                if (identity.channel != _storage.channel ||
                    preview.credential.channel != _storage.channel.name ||
                    inbox.closed ||
                    !identical(inbox, _phone)) {
                  throw LocalRpcError.denied;
                }
              },
            ),
          );
        },
        models: (params, recheck) =>
            DesktopModelAccess.forChannel(_storage.channel)
                .manage(params, recheck: recheck, fromPhone: true),
        check: (params, recheck) => _checks.phone(
          identity,
          preview.credential.sessionId,
          params,
          () async {
            await recheck();
            if (inbox.closed || !identical(inbox, _phone)) {
              throw LocalRpcError.denied;
            }
          },
        ),
        diagnostics: (params, recheck) async {
          if (preview.credential.channel != _storage.channel.name ||
              identity.channel != _storage.channel ||
              inbox.closed ||
              !identical(inbox, _phone)) {
            throw LocalRpcError.denied;
          }
          await recheck();
          final id = params['id'] as String;
          final payload = params['payload'] as String;
          final digest = await _storage.write(() async {
            await recheck();
            return _diagnostics.save(
              session: preview.credential.sessionId,
              peerDeviceId: preview.credential.peerDeviceId,
              id: id,
              payload: payload,
            );
          });
          await recheck();
          return <String, Object?>{
            'saved': true,
            'id': id,
            'session': preview.credential.sessionId,
            'sha256': digest,
          };
        },
        active: () => !inbox.closed && identical(inbox, _phone),
        request: (caller, method, params) {
          if (inbox.closed ||
              !identical(inbox, _phone) ||
              (_runs.work.pausedNewWork &&
                  const {
                    'chat.send',
                    'companion.decide',
                    'checklist.change',
                  }.contains(method))) {
            throw LocalRpcError.unavailable;
          }
          if (const {
            'chat.send',
            'companion.decide',
            'checklist.change',
          }.contains(method)) {
            return _storage.write(() async {
              if (inbox.closed || !identical(inbox, _phone)) {
                throw LocalRpcError.unavailable;
              }
              if (method == 'chat.send') {
                // 不从手机报文接受权限或档案。一次配对只使用双方实际选择的范围。
                final key = params['personaId'] as String;
                final partner = _partners[key];
                if (partner == null) throw LocalRpcError.denied;
                final input = Map<String, Object?>.of(params)
                  ..remove('personaId');
                final hasTodo = input.containsKey('quick');
                final quick = input.remove('quick');
                DesktopTodoAdmission? admission;
                if (hasTodo) {
                  if (quick is! bool ||
                      preview.credential.channel != _storage.channel.name ||
                      preview.credential.sessionId.isEmpty ||
                      !preview.credential.scopes.containsAll(
                        PartnerLinkScopes.todoScopes,
                      )) {
                    throw LocalRpcError.denied;
                  }
                  admission = DesktopTodoAdmission(
                    origin: quick
                        ? DesktopTodoOrigin.quick
                        : DesktopTodoOrigin.conversation,
                    pairing: pairing,
                    guard: verifyTodo,
                  );
                }
                input['preferences'] = _profileContexts[key] ?? '';
                // 普通手机消息不启动待办；只有原配对明确标记的新发话才有资格。
                return partner.chat.handle(
                  caller,
                  method,
                  input,
                  allowSchedule: preview.credential.scopes.containsAll(
                    PartnerLinkScopes.schedule,
                  ),
                  todoAdmission: admission,
                );
              }
              final result = await handle(caller, method, params);
              if (method == 'companion.decide') {
                _phoneDecisions++;
                if (result['kind'] == 'task' &&
                    const {'committed', 'undone'}.contains(result['status'])) {
                  _phoneTasks++;
                }
              }
              return result;
            });
          }
          if (method == 'chat.read') {
            final partner =
                _partners[params['personaId'] ?? PartnerPersonaKeys.dafeiyu];
            if (partner == null) throw LocalRpcError.denied;
            final request = Map<String, Object?>.of(params)
              ..remove('personaId');
            return partner.chat.handle(caller, method, request, forPhone: true);
          }
          // 只有已核验本次收藏回执的内部读取走这里。手机不能直接调用本机资料库。
          if (method == 'library.open') {
            return _notes.handle(caller, method, params);
          }
          return handle(caller, method, params);
        },
        onPersonalChanged: () => _phoneTasks++,
      ),
      preview: preview,
      database: leads.database,
      scope: (account: leads.scope.account, persona: leads.scope.persona),
      work: _runs.work,
      phoneBoard: phoneBoard,
      owner: identity,
    );
  }
}

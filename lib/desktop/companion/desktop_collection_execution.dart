part of 'desktop_plans.dart';

/// 每个已确认的收藏只引用本轮冻结的原件。核对回执时不重跑保存。
extension _CollectionExecution on DesktopPlans {
  Future<DesktopCollectionState?> _savedCollection(
    String id,
    FrozenStep step,
  ) => _notes.materialStore.verifiedCollection(
    operationId: _operationId(id, step),
    title: step.payload['title'] as String,
    body: step.payload['body'] as String,
    materials: _stepMaterials(step),
  );

  Future<List<String>> _saveCollection(
    LocalRpcIdentity caller,
    String id,
    FrozenStep step,
  ) async {
    final materials = _stepMaterials(step);
    final saved = await _notes.materialStore.saveCollection(
      caller: caller,
      operationId: _operationId(id, step),
      title: step.payload['title'] as String,
      body: step.payload['body'] as String,
      materials: materials,
      clock: _clock,
    );
    await _notes.materialStore.discardStages(materials);
    return saved;
  }

  Future<RpcValues> _collectionView(
    String id,
    FrozenStep step,
    String status,
    int version,
  ) async {
    final data = step.payload;
    final proof = data[_collectionProofKey] as RpcValues;
    final slots = <String, int>{};
    for (final binding in (proof['bindings'] as List).cast<RpcValues>()) {
      slots.putIfAbsent(
        binding['id'] as String,
        () => binding['attachment'] as int,
      );
    }
    final materials = _stepMaterials(step);
    DesktopCollectionState? saved;
    if (status == 'committed') {
      final receipt = await _receipt(step.operationId(id));
      saved = await _savedCollection(id, step);
      if (saved == null ||
          receipt == null ||
          receipt.status != 'committed' ||
          receipt.recordIdsJson != jsonEncode(saved.ids)) {
        throw LocalRpcError.failed;
      }
    }
    // 只给本机界面稳定序号和可读状态，不暴露原始消息摘要、存储路径及暂存文件。
    return {
      'planId': id,
      'kind': 'collection',
      'title': data['title'],
      'body': data['body'],
      'status': status,
      'version': version,
      'materials': [
        for (final item in materials)
          {
            ...item.publicWire,
            if (saved != null) 'result': _materialResult(item),
          },
      ],
      'collectionSlots': [for (final item in materials) slots[item.id]!],
      if (saved != null) ...{
        'recordId': saved.ids.first,
        'collectionReadings': [
          for (final item in saved.items)
            {
              'id': item.receipt.id,
              'source': item.receipt.source,
              'access': item.access.name,
            },
        ],
      },
    };
  }
}

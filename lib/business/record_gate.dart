/// 记录类型门禁与 folderPath 校验（契约 `12` §12.6.1；验收 T12、T13）。
///
/// ## T12：fail-closed 的三类负例（契约原文）
///
/// > **未注册 type、损坏 schema 和未知字段一律 fail-closed**，不能因注册缺失
/// > 退化为「全放行」。
///
/// 这三类必须**分开报**，因为它们指向三种不同的修复动作：
///
/// | 负例 | 错误码 | 用户/Agent 该做什么 |
/// |---|---|---|
/// | type 未注册 | `record-type-unknown` | 先注册这个类型 |
/// | schema 损坏（不是合法 JSON / 不是对象 / properties 不是对象） | `record-schema-corrupt` | 修 schema |
/// | 字段不在 schema 内 | `record-field-unknown` | 删掉那个字段，或给 schema 加上 |
///
/// **「fail-closed」的可执行形式**：校验器**没有**「放行未知字段」的参数。
/// 想放行就得改代码，而改代码会在 diff 里一眼可见。
///
/// ## T13：folderPath 的三类拒绝 + 前缀批量移动
///
/// 契约原文（§12.6.1）：「统一 `/` 分隔的相对路径，逐段 trim，null 表示未归档；
/// **拒绝空段、`.`、`..`、首尾分隔符、非法字符和超深路径**；全角斜杠归一，
/// 保留大小写」。
///
/// 「移动」是**确定性前缀批量 UPDATE**：路径边界匹配（`/技术` 是
/// `/技术/Flutter` 的前缀，但**不是** `/技术栈` 的前缀）、原子、幂等账本、
/// 命中/未动计数回执。
library;

import 'dart:convert';

/// 记录类型门禁的错误码（**闭集**，稳定）。
enum RecordGateCode {
  /// 类型未注册。
  typeUnknown('record-type-unknown'),

  /// schema 损坏（不是合法 JSON / 不是对象 / 结构不对）。
  schemaCorrupt('record-schema-corrupt'),

  /// 字段不在 schema 内（**不是静默丢弃**）。
  fieldUnknown('record-field-unknown'),

  /// 字段值不符合 schema 声明（类型/枚举/必填）。
  fieldInvalid('record-field-invalid'),

  /// 必填字段缺失。
  fieldMissing('record-field-missing'),

  /// `kind` 不在该类型的可选 kinds 闭集内。
  kindUnknown('record-kind-unknown');

  const RecordGateCode(this.wire);

  final String wire;

  static const List<String> allWires = <String>[
    'record-type-unknown',
    'record-schema-corrupt',
    'record-field-unknown',
    'record-field-invalid',
    'record-field-missing',
    'record-kind-unknown',
  ];
}

/// 一条门禁违规（**带字段名**，契约要求「返回稳定错误码及字段名」）。
class RecordGateViolation {
  const RecordGateViolation({
    required this.code,
    required this.field,
    this.detail,
  });

  final RecordGateCode code;

  /// 出问题的字段名（类型级错误时为 `type`）。
  ///
  /// **必须是字段名而不是字段值**：值里可能有用户正文。
  final String field;

  /// 补充说明（**不含用户正文**，只描述形状）。
  final String? detail;

  Map<String, Object?> toJson() => <String, Object?>{
    'code': code.wire,
    'field': field,
    if (detail != null) 'detail': detail,
  };
}

/// 一次门禁校验的结果。
class RecordGateResult {
  const RecordGateResult({required this.violations});

  final List<RecordGateViolation> violations;

  /// **违规非空即整条拒绝**（fail-closed，不是「剔除违规字段继续写」）。
  bool get blocked => violations.isNotEmpty;

  bool get ok => violations.isEmpty;

  List<String> get codes => <String>[
    for (final RecordGateViolation v in violations) v.code.wire,
  ];

  /// 涉及字段名（供模型逐条修正）。
  List<String> get fields => <String>[
    for (final RecordGateViolation v in violations) v.field,
  ];

  Map<String, Object?> toJson() => <String, Object?>{
    'ok': ok,
    'violations': <Object?>[for (final RecordGateViolation v in violations) v.toJson()],
  };
}

/// 一个已注册的记录类型（`record_types` 行的内存投影）。
class RegisteredRecordType {
  const RegisteredRecordType({
    required this.typeKey,
    required this.schemaJson,
    this.isActive = true,
  });

  final String typeKey;

  /// 类型的 JSON Schema 原文。
  final String schemaJson;

  /// 是否启用（停用的类型不接受新记录）。
  final bool isActive;
}

/// 记录类型门禁（T12 的判据本体）。
///
/// **纯逻辑、零写入**：它只回答「这条记录能不能写」，不碰数据库。
/// 注册表以 [RegisteredRecordType] 列表传入——这样「未注册」这件事
/// 在测试里可以精确构造。
abstract final class RecordTypeGate {
  /// 校验一条记录（`type` / `kind` / `fields`）。
  ///
  /// 顺序（**不可换**）：
  /// 1. type 已注册且启用；
  /// 2. schema 可解析且形状正确；
  /// 3. kind 在闭集内；
  /// 4. 每个字段都在 schema 内（**未知字段整条拒绝**）；
  /// 5. 必填字段齐全；
  /// 6. 字段值类型符合。
  static RecordGateResult check({
    required String? typeKey,
    required Map<String, RegisteredRecordType> registry,
    String? kind,
    Map<String, Object?> fields = const <String, Object?>{},
  }) {
    final List<RecordGateViolation> violations = <RecordGateViolation>[];

    // ---- 1. type 已注册且启用 ----
    final String? key = typeKey;
    if (key == null || key.isEmpty) {
      return const RecordGateResult(
        violations: <RecordGateViolation>[
          RecordGateViolation(code: RecordGateCode.typeUnknown, field: 'type'),
        ],
      );
    }
    final RegisteredRecordType? type = registry[key];
    if (type == null || !type.isActive) {
      return RecordGateResult(
        violations: <RecordGateViolation>[
          RecordGateViolation(
            code: RecordGateCode.typeUnknown,
            field: 'type',
            detail: type == null ? '未注册' : '已停用',
          ),
        ],
      );
    }

    // ---- 2. schema 可解析 ----
    final _SchemaShape? schema = _SchemaShape.parse(type.schemaJson);
    if (schema == null) {
      return const RecordGateResult(
        violations: <RecordGateViolation>[
          RecordGateViolation(
            code: RecordGateCode.schemaCorrupt,
            field: 'type',
          ),
        ],
      );
    }

    // ---- 3. kind 闭集 ----
    final String? k = kind;
    if (k != null && schema.kinds.isNotEmpty && !schema.kinds.contains(k)) {
      violations.add(
        RecordGateViolation(
          code: RecordGateCode.kindUnknown,
          field: 'kind',
          detail: '不在 ${schema.kinds.join("/")} 内',
        ),
      );
    }

    // ---- 4. 未知字段（**整条拒绝**）----
    for (final String field in fields.keys) {
      if (!schema.properties.containsKey(field)) {
        violations.add(
          RecordGateViolation(
            code: RecordGateCode.fieldUnknown,
            field: field,
            detail: '不在 schema 声明的字段内',
          ),
        );
      }
    }

    // ---- 5. 必填字段 ----
    for (final String required in schema.required) {
      if (!fields.containsKey(required) || fields[required] == null) {
        violations.add(
          RecordGateViolation(code: RecordGateCode.fieldMissing, field: required),
        );
      }
    }

    // ---- 6. 字段值类型 ----
    for (final MapEntry<String, Object?> e in fields.entries) {
      final _FieldSpec? spec = schema.properties[e.key];
      if (spec == null) continue; // 已在第 4 步报过。
      if (!spec.accepts(e.value)) {
        violations.add(
          RecordGateViolation(
            code: RecordGateCode.fieldInvalid,
            field: e.key,
            detail: '期望 ${spec.type}',
          ),
        );
      }
    }

    return RecordGateResult(violations: violations);
  }

  /// 默认注册的内置类型（**只有 `note`**，契约 §12.6.1 原文）。
  ///
  /// bill / food / price / review **不恢复为内置类型**；`file_library` 是
  /// 独立文件资产模型，**不伪装成 record_types**。
  ///
  /// `note` 的 schema 里声明 `kind` 闭集（`memo`/`diary`/`review`/`knowledge`）
  /// ——契约：「note 的 kind 必填、缺省 memo；非 note 可空」。
  static const RegisteredRecordType builtinNote = RegisteredRecordType(
    typeKey: 'note',
    schemaJson: '{"type":"object","required":["title"],'
        '"properties":{'
        '"title":{"type":"string"},'
        '"bodyMd":{"type":"string"},'
        '"kind":{"type":"string","enum":["memo","diary","review","knowledge"]},'
        '"folderPath":{"type":"string"},'
        '"occurredAt":{"type":"string"}'
        '}}',
  );

  /// 生产初始化时的默认注册表（幂等：重复调用得到同一个结果）。
  static Map<String, RegisteredRecordType> defaultRegistry() =>
      <String, RegisteredRecordType>{'note': builtinNote};
}

/// schema 的形状（只取门禁需要的三样：properties / required / kinds）。
class _SchemaShape {
  const _SchemaShape({
    required this.properties,
    required this.required,
    required this.kinds,
  });

  final Map<String, _FieldSpec> properties;
  final List<String> required;

  /// `kind` 字段的 enum（空 = 该类型不限制 kind）。
  final List<String> kinds;

  /// 解析 schema。**返回 null 表示损坏**（不抛异常：门禁要把「损坏」
  /// 当成一种可回报的结局，而不是让上层崩掉）。
  ///
  /// **用 `dart:convert` 而不是手写解析器**：首版我手搓了一个极简 JSON
  /// 解析器（约 180 行），那是纯粹的自找麻烦——标准库的 `jsonDecode`
  /// 早已正确实现，手写版只会引入自己的 bug（转义、数字、尾逗号边界）。
  /// 这类「为了不引依赖而手写标准功能」的冲动，在 `dart:convert` 这种
  /// 内置库里毫无理由。
  static _SchemaShape? parse(String raw) {
    Object? decoded;
    try {
      decoded = jsonDecode(raw);
    } catch (_) {
      return null;
    }
    if (decoded is! Map) return null;

    final Object? rawProps = decoded['properties'];
    if (rawProps is! Map) return null;
    final Map<String, _FieldSpec> props = <String, _FieldSpec>{};
    for (final MapEntry<Object?, Object?> e in rawProps.entries) {
      final Object? key = e.key;
      if (key is! String) return null;
      final Object? value = e.value;
      if (value is! Map) return null;
      final Object? t = value['type'];
      if (t is! String) return null;
      props[key] = _FieldSpec(type: t);
    }

    final Object? rawRequired = decoded['required'];
    final List<String> required = <String>[];
    if (rawRequired != null) {
      if (rawRequired is! List) return null;
      for (final Object? r in rawRequired) {
        if (r is! String) return null;
        required.add(r);
      }
    }

    // kind 的 enum 从 properties.kind.enum 取（note 的 schema 这样声明）。
    final Object? kindProp = rawProps['kind'];
    List<String> kinds = <String>[];
    if (kindProp is Map) {
      final Object? rawEnum = kindProp['enum'];
      if (rawEnum is List) {
        kinds = <String>[
          for (final Object? v in rawEnum)
            if (v is String) v,
        ];
      }
    }

    return _SchemaShape(properties: props, required: required, kinds: kinds);
  }
}

/// 一个字段的期望类型。
class _FieldSpec {
  const _FieldSpec({required this.type});

  final String type;

  /// 值是否被接受（**宽松**：只查 JSON 类型的粗类）。
  ///
  /// 为什么不严格校验 `format` / `pattern`：那些属于「字段值语义」，
  /// 而契约把门禁的职责限定在「有明确归宿」（类型 + 必填 + 枚举）。
  /// 过度校验会让合法数据被拒，那比放行更难排查。
  bool accepts(Object? value) {
    if (value == null) return true; // 可空由 required 决定，不在这里判。
    switch (type) {
      case 'string':
        return value is String;
      case 'integer':
        return value is int;
      case 'number':
        return value is num;
      case 'boolean':
        return value is bool;
      case 'array':
        return value is List;
      case 'object':
        return value is Map;
      default:
        return true; // 未知 type 不拦（schema 自身的问题，不该怪数据）。
    }
  }
}

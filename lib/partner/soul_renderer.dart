/// L0 渲染产物（`SOUL.md`）的落盘。
///
/// ## 这个文件补的是什么
///
/// 契约 `04` §4.2 前置裁定 C 原文：
///
/// > **L0 不进伙伴域目录树；`SOUL.md` 是运行期渲染产物，不是第二真源。**
/// > 目录树里的 `SOUL.md` 是**运行期渲染产物**——L0 正文的副本，供导出与阅读，
/// > Agent 不可写，不承担任何「锚点」职责。
///
/// 也就是说 `SOUL.md` **应当存在**（供导出/阅读），但它不是真源。
///
/// ## 修前的状态
///
/// 设备实测（`emulator-5630`，引擎装起后）：
///
/// ```
/// ls files/personas/dafeiyu/SOUL.md      → No such file
/// ls files/personas/dafeiyu/MEMORY.md    → No such file
/// ls files/personas/dafeiyu/self_state.md → No such file
/// ```
///
/// 而 `lib/partner/persona_prompt.dart` 里的 `PersonaPrompt` / `PersonaParseResult`
/// **只在定义处出现，没有任何生产消费者**——资产 YAML 打进包了
/// （`assets/flutter_assets/assets/prompts_src/partner/persona/dafeiyu.yaml`），
/// 但没人读它来生成目录树里的副本。
///
/// ## 为什么不阻塞对话
///
/// 人格 prompt 是**运行期在内存里拼**的（`PersonaRenderer` + `PersonaSnapshot`），
/// 不依赖 `SOUL.md`。所以缺这个文件不影响伙伴说话——它影响的是
/// **导出与阅读**（包里的 `personas/<key>/SOUL.md` 是空的）。
///
/// 因此这是一个**产品面缺口**，不是运行时故障。
library;

import '../core/logging/app_logger.dart';
import '../data/memory/memory_document.dart';
import '../data/memory/memory_errors.dart';
import '../data/memory/memory_path_jail.dart';
import '../data/memory/memory_store.dart';
import 'persona_prompt.dart';

/// 把 L0 正文写成 `personas/<key>/SOUL.md`（幂等）。
///
/// 返回是否真的写了。`false` 的三种原因都留痕，不静默：
/// - 资产 YAML 缺失/格式错（`PersonaParseFailure`）；
/// - 内容与现有 `SOUL.md` 逐字节相同（**不重复写**，避免无谓的 revision 增长）；
/// - 写失败（`MemoryWriteException`）。
///
/// ## 为什么用 `existingRevision`
///
/// `MemoryStore.write` 要求调用方给出「我以为当前是第几版」。这里传 0 表示
/// 「按新对象写」——`SOUL.md` 是**渲染产物**，不参与 L1/L3 的版本链，
/// 每次覆盖即可。真源在资产 YAML，那边有它自己的版本管理。
Future<bool> persistSoulRendered({
  required MemoryStore store,
  required String personaKey,
  required Future<String?> Function(String path) readAsset,
  DateTime Function()? clock,
}) async {
  final PersonaParseResult parsed = await PersonaPromptParser.parse(
    personaKey: personaKey,
    readAsset: readAsset,
  );
  if (!parsed.ok) {
    AppLogger.instance.w(
      'SOUL 渲染跳过 reason=${parsed.code} persona=$personaKey',
      tag: LogTag.db,
    );
    return false;
  }

  final String body = parsed.prompt!.content;
  if (body.trim().isEmpty) {
    AppLogger.instance.w(
      'SOUL 渲染跳过 reason=empty-content persona=$personaKey',
      tag: LogTag.db,
    );
    return false;
  }

  // **逐字节相同就不写**：内容没变的渲染不该推进 revision，也不该让盘上
  // 文件的 mtime 跳动（导出侧与索引侧都会据此判断「有没有新东西」）。
  // 读失败或解析失败一律当作「不同」，走原写入路径——比较是优化，不是闸门。
  if (await _isSameBodyOnDisk(
    store,
    personaKey,
    MemoryArea.soul.segment,
    body,
  )) {
    AppLogger.instance.d(
      'SOUL 渲染跳过 reason=identical-content persona=$personaKey bytes=${body.length}',
      tag: LogTag.db,
    );
    return true;
  }

  final DateTime now = (clock ?? DateTime.now)();
  final int diskRevision =
      await _currentRevision(store, personaKey, MemoryArea.soul.segment);
  try {
    await store.write(
      personaKey: personaKey,
      relativePath: MemoryArea.soul.segment,
      // **必填字段清单来自 `memory_write_validator.dart`**：
      // `_requiredCommonFields`（summary/updated_at/sources/type/status）+
      // `_requiredIdentityFields`（id/revision/backing_mode/persona_key）。
      // 少一个就 `MemoryWriteErrorCode.invalid`——第一次实现就栽在这里
      // （设备日志 `SOUL 渲染失败 code=invalid`）。
      frontMatter: <String, Object?>{
        'id': 'soul-$personaKey',
        // **渲染产物不参与版本链**：revision 恒 1，每次覆盖。
        'revision': diskRevision + 1,
        'persona_key': personaKey,
        // **`backing_mode` 是二值闭集**（`memory_types.dart` 的 `BackingMode`）。
        //
        // 选 `retiring` 而不是 `recheckable`：后者要求 `sources.first` 是
        // **业务域指针**（`task:`/`record:`/`event:`，见 `BusinessDomainPointer.prefixes`），
        // 而 L0 锚点的真源是**资产文件**，不是业务事实。
        // 硬套 `recheckable` 会报 `authority_not_business_domain`。
        'backing_mode': 'retiring',
        // **类型闭集里的正确值是 `anchor`，不是 `soul`**——
        // 第一次实现写了 `soul`，校验器报 `closed_set:type=soul`。
        // 枚举定义在 `memory_types.dart` 的 `MemoryType.anchor`。
        'type': 'anchor',
        'status': 'active',
        'summary': 'L0 锚点渲染产物（真源：资产 YAML）',
        'updated_at': now.toUtc().toIso8601String(),
        // 来源是资产文件，不是某条经历。
        // **`sources` 必须可解析**（`_isResolvableSource`）：接受
        // `session:` / `event:` / `task:` / `record:` / `file:` 五种前缀，
        // 其余一律要求出现在 `knownObjectIds` 里。
        //
        // 用 `file:` 指向资产 YAML 本身——这是**真实来源**（渲染产物的
        // 内容确实来自那个文件），不是自证。对应路径通过
        // `extra.knownFilePaths` 注入，否则解析器会报 `source_unresolved`。
        'sources': <String>['file:${PersonaPromptParser.assetPathFor(personaKey)}'],
      },
      body: body,
      // **必须读现有 revision**：传 0 在文件已存在时会报
      // `baseline_stale:claimed=0,disk=N`（设备实测踩过）。
      // `existingRevision` = **磁盘当前值**（乐观并发校验），
      // front-matter 的 `revision` = **当前+1**（校验器要求 `revision_not_next` 不成立）。
      // 两者不是同一个量，混用会分别报 `baseline_stale` 与 `revision_not_next`。
      existingRevision: diskRevision,
      // 把资产路径注入「已知文件」集合，让 `file:` 来源能解析。
      extra: MemoryValidationContextExtra(
        knownFilePaths: <String>{
          PersonaPromptParser.assetPathFor(personaKey),
        },
      ),
      actorKind: 'persona-render',
      note: 'L0 渲染产物（契约 04 §4.2 前置裁定 C）',
    );
    AppLogger.instance.i(
      'SOUL 渲染完成 persona=$personaKey bytes=${body.length}',
      tag: LogTag.db,
    );
    return true;
  } on MemoryWriteException catch (error) {
    AppLogger.instance.w(
      'SOUL 渲染失败 code=${error.code.name} detail=${error.detail} persona=$personaKey',
      tag: LogTag.db,
    );
    return false;
  } catch (error) {
    AppLogger.instance.w(
      'SOUL 渲染失败 type=${error.runtimeType} persona=$personaKey',
      tag: LogTag.db,
    );
    return false;
  }
}

/// 盘上 `SOUL.md` 的正文是否与待写正文逐字节相同。
///
/// 比较分两步：先比长度（长度不同必然不同，省掉整串比较），再比字符串。
/// 读不到、解析不出正文、抛异常一律返回 `false`（当作「不同」）——
/// 短路只是省一次写，不能因为读侧出问题就让渲染整体失败。
Future<bool> _isSameBodyOnDisk(
  MemoryStore store,
  String personaKey,
  String relativePath,
  String body,
) async {
  try {
    final String? raw = await store.readRaw(personaKey, relativePath);
    if (raw == null || raw.isEmpty) return false;
    final String? existing = MemoryDocument.tryParse(raw)?.body;
    if (existing == null) return false;
    if (existing.length != body.length) return false;
    return existing == body;
  } catch (_) {
    return false;
  }
}

/// 读某个心智对象当前的 `revision`（不存在时返回 0）。
///
/// **为什么必须读**：`MemoryStore.write` 用 `existingRevision` 做乐观并发校验，
/// 传 0 在文件已存在时会报 `baseline_stale:claimed=0,disk=N`。
/// 渲染产物每次覆盖，但「覆盖」仍要先声明「我知道现在是第几版」。
Future<int> _currentRevision(
  MemoryStore store,
  String personaKey,
  String relativePath,
) async {
  try {
    final String? raw = await store.readRaw(personaKey, relativePath);
    if (raw == null || raw.isEmpty) return 0;
    final MemoryDocument? doc = MemoryDocument.tryParse(raw);
    final Object? rev = doc?.frontMatter['revision'];
    return rev is int ? rev : 0;
  } catch (_) {
    return 0;
  }
}

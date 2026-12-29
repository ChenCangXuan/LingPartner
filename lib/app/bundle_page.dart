/// 导出 / 导入的产品面（契约 `10` §10.2、§10.5.1；W7-2）。
///
/// ## 这一页解决什么
///
/// 本页把导出、检查与导入接成产品流程，用户可导出到文件，也可从文件导入。
///
/// ## 导入必须两阶段（§10.5.1 第 1、2 条）
///
/// > `inspect` 是只读阶段……不完整或损坏的包 fail-closed，**不写任何域**。
/// > inspect 结果就是总确认卡摘要：同一次确认冻结导入提案，**不二次弹卡**。
///
/// 页面顺序固定为：选包 → 检查 → 显示「新增/相同/冲突」→ 用户确认导入。
/// `apply` 只接受 `inspect` 产出的 [ImportPlan]，检查前不提供导入动作。
///
/// ## 失败必须可读且有稳定码（AGENTS §9）
///
/// 四类失败各有稳定码与一句人话：坏 manifest / hash 不符 / 引用不存在 / 写失败。
/// 这条纪律的反面是「点了没反应」和「失败也显示成功」——两者都会让用户以为
/// 数据已经导出或已经导入，那比报错严重得多。
///
/// ## 包怎么离开设备、怎么进来
///
/// 导出结果可打开目录或分享压缩包；导入可从系统选择 zip：
///
/// | 方向 | 机制 |
/// |---|---|
/// | 出去 | 成功卡「打开目录」`ACTION_VIEW` + FileProvider `content://`；「分享这个包」原生把目录打成 zip 后 `ACTION_SEND`（`dshpartner/file_open` 的 `openDirectory` / `shareDirectory`，与既有 `openFile` 同一通道、同一 FileProvider 共享面） |
/// | 进来 | 「从系统选择导入包（zip）」→ `dshpartner/documentPicker` 的 `pickBundleZip`（`ACTION_OPEN_DOCUMENT`，复用既有 ActivityResult 机制）→ 原生把 zip 复制进 `files/inbox/` → Dart 解压 → 成为「已选中」的候选 |
///
/// `exports/` 下的包仍在下拉里可选，旧包照常导入。文件段按普通域写入热层。
library;

import '../widgets/common/app_choice_field.dart';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path/path.dart' as p;

import '../bundle/bundle_exporter.dart';
import '../bundle/bundle_importer.dart';
import '../bundle/bundle_manifest.dart';
import '../bundle/import_ledger.dart' show ImportVerdict;
import '../business/record_domain_executor.dart';
import '../business/task_domain_executor.dart';
import '../core/extensions/context_extension.dart';
import '../core/logging/app_logger.dart';
import '../core/theme/app_icon_size.dart';
import '../core/theme/app_spacing.dart';
import '../core/theme/partner_token_colors.dart';
import '../core/theme/partner_typography.dart';
import '../data/db/db_names.dart';
import '../data/partner_data_layer.dart';
import '../services/file_library/file_open_channel.dart';
import '../widgets/common/app_button.dart';
import '../widgets/common/app_card.dart';
import '../widgets/common/app_overflow_menu.dart';
import '../widgets/common/app_section_title.dart';
import '../widgets/common/app_top_bar.dart';
import '../writechain/write_chain.dart' show DomainExecutor;

import 'package:dshpartner/core/theme/app_icons.dart';
/// 一次失败的稳定码 + 一句人话。
///
/// [code] 直接来自内核（`BundleExportException.code` / `ImportPlan.fatalReasons`
/// 的前缀 / `ImportApplyReport.failures`），**不在这里重新发明一套码**；
/// [message] 是给人看的说明，不含路径与异常原文（AGENTS §9）。
class BundleFailure {
  const BundleFailure(this.code, this.message);

  final String code;
  final String message;
}

/// 稳定码 → 人话（四类失败 + 兜底）。
///
/// **公开成顶层函数**：单测要逐类断言这四句话，而不是只看「有错误文案」。
String bundleFailureText(String code, {int? committedSteps}) {
  if (code == 'manifest_missing' || code.startsWith('manifest_invalid')) {
    return '导入包已损坏，或不是本应用导出的有效数据包';
  }
  if (code.startsWith('record_hash_mismatch') ||
      code.startsWith('memory_coverage_mismatch')) {
    return '数据包校验不通过，文件可能已被修改或传输损坏';
  }
  if (code.startsWith('manifest_path_missing') ||
      code.startsWith('unknown_layout_path') ||
      code.startsWith('tasks_missing') ||
      code.startsWith('record_frontmatter_invalid')) {
    return '数据包内容不完整，部分文件缺失或路径异常';
  }
  if (code.startsWith('write_chain')) {
    // **按实际提交步数说**：写链跨域不合并事务，前面已提交的步骤是真的
    // 提交了（`lib/writechain/write_chain.dart::_commitBatch` 的既定语义）。
    // 把「写了 68 步里的 60 步」说成「已回滚」，用户会以为不用管，
    // 实际库里已经有半份数据（`docs/decisions/2026-11-17-四条导入缺陷裁定.md`
    // §三 裁定二）。
    final int steps = committedSteps ?? 0;
    if (steps <= 0) {
      return '写入本机失败，什么都没有写进去（$code）';
    }
    return '写入本机失败，已经写进去 $steps 步，剩下的没有做（$code）';
  }
  // ---- 记忆侧的十三种致命项（契约 `09` §9.6.3）----
  //
  // **句子本体不带路径**：码里带着 `<相对路径>` 或 `<personaKey>`，句子只
  // 说是哪一类问题；路径仍由失败卡下面那行「错误码」原样给出
  // （`_FailureCard`），用户可复制。这些判定全在 `inspect` 阶段，
  // `apply` 直接拒绝执行，所以「整包被拒，本机一条都没写入」是事实。
  if (code.startsWith('memory_invalid:')) {
    // `memory_invalid:<code.name>:<相对路径>`，`code.name` 是
    // `lib/data/memory/memory_errors.dart::MemoryErrorCode` 的**枚举名**
    // （不是 wire 串）。四个取值的处置完全不同——改内容 / 改引用 / 重读 /
    // 重试——压成一句等于让用户用同一种办法对待四种原因，故各有一句。
    final String? name = _codeSegmentAfter(code, 'memory_invalid:');
    if (name == 'invalid') {
      return '包里有记忆文件不合规范（文件名或内容没通过完整性检查），整包被拒，本机一条都没写入（$code）';
    }
    if (name == 'unknownCommit') {
      return '包里有记忆文件引用了找不到的记忆条目，整包被拒，本机一条都没写入（$code）';
    }
    if (name == 'conflict') {
      return '包里有记忆文件的版本号与本机对不上，整包被拒，本机一条都没写入（$code）';
    }
    if (name == 'unavailable') {
      return '读不了本机的记忆目录，这次导入没有开始，本机一条都没写入（$code）';
    }
    // 其余 `code.name`（含解析不出）：仍要给出「包坏了」这一层信息，
    // 不落总兜底——总兜底既不说是包的问题，也不说本机有没有被写脏。
    return '包里有记忆文件没通过完整性检查，整包被拒，本机一条都没写入（$code）';
  }
  for (final MapEntry<String, String> entry in _memoryFatalTexts.entries) {
    if (code.startsWith(entry.key)) {
      return '${entry.value}（$code）';
    }
  }
  if (code.startsWith('memory:')) {
    // **apply 阶段的单条失败**（形如 `memory:invalid:<sourceId>`）：写链跨域
    // 不合并事务，其他条目可能已经提交，所以这里刻意不说「一条都没写入」。
    return '有一条记忆没能写进去，原因见错误码（$code）';
  }
  if (code == 'inspect_failed') {
    return '检查这个包时出错了，没有写入任何数据（$code）';
  }
  if (code == 'layout_incomplete') {
    // 这一条是**导出侧**的失败：布局版本对不上，当前版本不认识包里的
    // 某些路径，整包被拒、一个文件也没写出（fail-closed）。
    // 用户能做的是升级应用，不是修数据。
    return '这次导出被本版本还不认识的路径挡住了，什么都没有写出。先把应用升级到最新版本再试（$code）';
  }
  return '导出 / 导入没有完成（$code）';
}

/// `<prefix><第一段>:<余下>` 里的第一段（用来取 `memory_invalid:<code.name>:` 的
/// 枚举名）；没有第二段时返回 null。
String? _codeSegmentAfter(String code, String prefix) {
  final String rest = code.substring(prefix.length);
  final int colon = rest.indexOf(':');
  if (colon < 0) return null;
  return rest.substring(0, colon);
}

/// 记忆侧其余九种致命项的一句话（句子里不带路径，路径由「错误码」行给出）。
///
/// 与 [bundleFailureText] 的 `memory_invalid:` 分支分开放，是因为那一条要先按
/// `code.name` 分成四句，不能压成表里一行。
const Map<String, String> _memoryFatalTexts = <String, String>{
  'memory_filename_mismatch': '包里有记忆文件的文件名与它自己声明的编号不一致，整包被拒，本机一条都没写入',
  'memory_frontmatter_invalid': '包里有记忆文件的头部信息读不出来，整包被拒，本机一条都没写入',
  'memory_id_missing': '包里有记忆文件没写编号，整包被拒，本机一条都没写入',
  'memory_section_key_invalid': '包里有自叙事段的文件名与它的段名对不上，整包被拒，本机一条都没写入',
  'memory_portrait_date_invalid': '包里有画像的日期读不出来，整包被拒，本机一条都没写入',
  'memory_portrait_name_mismatch': '包里有画像的文件名与它的日期不一致，整包被拒，本机一条都没写入',
  'memory_path_unknown': '包里出现了本版本不认识的记忆目录，整包被拒，本机一条都没写入',
  'persona_not_allowed': '包里带的是本机没有的人格，整包被拒，本机一条都没写入',
};

/// 导出与导入页。
class BundlePage extends StatefulWidget {
  const BundlePage({
    super.key,
    required this.dataLayer,
    this.exportsRoot,
    this.inboxRoot,
    this.clock,
    this.bundleIdFactory,
    this.bundleArchivePicker,
    this.fileOpenChannel,
  });

  /// 三库 + 心智目录的句柄。**必填**：本页不自己开库，也不缓存跨页实例。
  final PartnerDataLayer dataLayer;

  /// 导出落点；默认 `<filesDir>/exports`（`PartnerPaths.exportsDir`）。
  final Directory? exportsRoot;

  /// 外部导入包的解压落点；默认 `<filesDir>/inbox`（`PartnerPaths.inboxDir`）。
  final Directory? inboxRoot;

  /// 时钟（单测注入固定值，让包 ID 与 manifest 时间可复现）。
  final DateTime Function()? clock;

  /// 包 ID 生成器（单测注入固定值）。
  final String Function()? bundleIdFactory;

  /// 系统文件选择器（默认走原生 `pickBundleZip`；单测注入替身）。
  final BundleArchivePicker? bundleArchivePicker;

  /// 目录打开 / 分享（默认走 `dshpartner/file_open`；单测注入替身）。
  final FileOpenChannel? fileOpenChannel;

  /// 导出成功后展示的路径条数上限（避免长列表把结果卡撑爆）。
  static const int shownPaths = 12;

  static const ValueKey<String> exportButton = ValueKey<String>(
    'bundle.export.button',
  );
  static const ValueKey<String> exportProgress = ValueKey<String>(
    'bundle.export.progress',
  );
  static const ValueKey<String> exportResult = ValueKey<String>(
    'bundle.export.result',
  );

  /// 成功卡的「打开目录」（A4-②）。
  static const ValueKey<String> openExportDirButton = ValueKey<String>(
    'bundle.export.openDir',
  );

  /// 成功卡的「分享这个包」（A4-②）。
  static const ValueKey<String> shareExportBundleButton = ValueKey<String>(
    'bundle.export.share',
  );

  /// 「从系统选一个包（zip）」（A4-③）。
  static const ValueKey<String> pickBundleButton = ValueKey<String>(
    'bundle.import.pickSystem',
  );

  /// 选包/解包失败（与导入失败分开：这不是包本身的问题）。
  static const ValueKey<String> pickFailure = ValueKey<String>(
    'bundle.import.pickFailure',
  );

  static const ValueKey<String> bundlePicker = ValueKey<String>(
    'bundle.import.picker',
  );

  /// 「已选（系统选择）：<包名>」那一行（R2e）。
  ///
  /// **SAF 选的包不进下拉**：下拉的数据源只有 `exports/`（`_refreshCandidates`），
  /// 把 `inbox/` 解出来的目录塞进 `_selectedBundlePath` 会让 `DropdownButtonFormField`
  /// 的 `items` 里找不到匹配 `initialValue`，直接命中 Flutter 断言红屏。
  static const ValueKey<String> safSelection = ValueKey<String>(
    'bundle.import.safSelection',
  );

  /// 清除系统选择的包（只清 `_safBundlePath`，不动下拉里的兼容选择）。
  static const ValueKey<String> safClearButton = ValueKey<String>(
    'bundle.import.safClear',
  );

  /// 没有可导入包时的空态文案（**独立 key**：它和选择器不会同时出现，
  /// 共用一个 key 会让「下拉框在不在」在测试里无法判断）。
  static const ValueKey<String> bundleEmpty = ValueKey<String>(
    'bundle.import.empty',
  );
  static const ValueKey<String> inspectButton = ValueKey<String>(
    'bundle.import.inspectButton',
  );
  static const ValueKey<String> inspectSummary = ValueKey<String>(
    'bundle.import.summary',
  );
  static const ValueKey<String> applyButton = ValueKey<String>(
    'bundle.import.applyButton',
  );
  static const ValueKey<String> applyResult = ValueKey<String>(
    'bundle.import.result',
  );
  static const ValueKey<String> failure = ValueKey<String>('bundle.failure');

  @override
  State<BundlePage> createState() => _BundlePageState();
}

class _BundlePageState extends State<BundlePage> {
  late final Directory _exportsRoot =
      widget.exportsRoot ??
      Directory(p.join(widget.dataLayer.filesDir, PartnerPaths.exportsDir));

  /// 外部导入包的解压落点（`inbox/`，`PartnerPaths` 已登记的中转目录）。
  late final Directory _inboxRoot =
      widget.inboxRoot ??
      Directory(p.join(widget.dataLayer.filesDir, PartnerPaths.inboxDir));

  late final BundleArchivePicker _picker =
      widget.bundleArchivePicker ?? const BundleArchivePicker();
  late final FileOpenChannel _opener =
      widget.fileOpenChannel ?? FileOpenChannel();

  String _appVersion = '';
  String _appBuild = '';

  bool _exporting = false;
  ExportResult? _exportResult;
  BundleFailure? _exportFailure;

  List<Directory> _candidates = const <Directory>[];
  String? _selectedBundlePath;

  /// 系统文件选择器（SAF）解到 `inbox/` 的包路径（R2e）。
  ///
  /// **与 [_selectedBundlePath] 分开是刻意的**：下拉的 `items` 只来自
  /// `exports/`，而 SAF 包在 `inbox/`——写进同一个字段会让
  /// `DropdownButtonFormField` 的 `initialValue` 在 `items` 里找不到匹配项，
  /// 命中 Flutter「there should be exactly one item with [DropdownButton]'s
  /// value」断言，整页红屏。SAF 包改由独立一行展示，不进下拉。
  String? _safBundlePath;

  bool _inspecting = false;
  bool _applying = false;
  bool _picking = false;
  ImportPlan? _plan;
  ImportApplyReport? _applyResult;
  BundleFailure? _importFailure;

  /// 选包/解包阶段的失败（与「包内容有问题」分开显示）。
  BundleFailure? _pickFailure;

  /// 最近一次「打开目录 / 分享」的结果（成功不弹条，失败才说）。
  String? _openNotice;

  @override
  void initState() {
    super.initState();
    _loadPackageInfo();
    // 「进页就读一次」：导出目录是用户唯一能看到的包来源，读失败就显示空。
    _refreshCandidates();
  }

  Future<void> _loadPackageInfo() async {
    try {
      final PackageInfo info = await PackageInfo.fromPlatform();
      if (!mounted) return;
      setState(() {
        _appVersion = info.version;
        _appBuild = info.buildNumber;
      });
    } catch (_) {
      // 单测与桌面环境下没有平台通道：留空即可，不在 manifest 里编版本号。
    }
  }

  /// 导入用的包目录：**`_safBundlePath` 优先，否则 `_selectedBundlePath`**。
  ///
  /// 两者都为空时仍然 `throw StateError`（按钮此时是 disabled 的，抛出来是
  /// 「调用顺序错了」的兜底，不是可恢复分支）。
  Directory get _bundleDirForImport {
    final String? saf = _safBundlePath;
    final String? selected = saf ?? _selectedBundlePath;
    if (selected == null) {
      throw StateError('尚未选择导入包');
    }
    return Directory(selected);
  }

  /// 枚举 `exports/` 下**真的有 manifest.yaml** 的子目录。
  Future<void> _refreshCandidates() async {
    final List<Directory> found = <Directory>[];
    try {
      if (await _exportsRoot.exists()) {
        await for (final FileSystemEntity entity
            in _exportsRoot.list(followLinks: false)) {
          if (entity is! Directory) continue;
          if (await File(p.join(entity.path, 'manifest.yaml')).exists()) {
            found.add(entity);
          }
        }
      }
    } on FileSystemException catch (error) {
      AppLogger.instance.w(
        '导出目录不可读 kind=${error.runtimeType}',
        tag: LogTag.db,
      );
    }
    found.sort((Directory a, Directory b) => b.path.compareTo(a.path));
    if (!mounted) return;
    setState(() {
      _candidates = found;
      if (_selectedBundlePath != null &&
          !found.any((Directory d) => d.path == _selectedBundlePath)) {
        _selectedBundlePath = null;
      }
    });
  }

  /// `BundleExportException.detail` 的片段条数（只计数，不读出内容）。
  ///
  /// `detail` 是 `;` 分隔的诊断片段，绝大多数片段本身就是路径：日志里
  /// 只留条数，既能判断「几条路径出的问题」，又不把路径带出去。
  static int _detailPartCount(String detail) => detail
      .split(';')
      .where((String part) => part.trim().isNotEmpty)
      .length;

  // -------------------------------------------------------------------------
  // 导出
  // -------------------------------------------------------------------------

  Future<void> _runExport() async {
    setState(() {
      _exporting = true;
      _exportResult = null;
      _exportFailure = null;
    });
    try {
      final ExportResult result = await BundleExporter(
        dataLayer: widget.dataLayer,
        // 人格提示词快照在 Flutter 资产里（`assets/prompts_src/partner/persona/`）。
        // `lib/bundle/` 是纯 Dart 层不能引 Flutter，所以读入口由装配处注入。
        // **读不到返回 null，不抛、不写空串**：空串会被当成有效快照进包，
        // 导出侧的 knownGaps 也会失去这条缺口（内核据此记缺口）。
        assetReader: (String path) async {
          try {
            return await rootBundle.loadString(path);
          } catch (_) {
            return null;
          }
        },
        options: ExportOptions(
          appVersion: _appVersion,
          appBuild: _appBuild,
          timezone: widget.clock?.call().timeZoneName,
          bundleIdFactory: widget.bundleIdFactory,
          clock: widget.clock,
        ),
      ).exportTo(_exportsRoot);
      if (!mounted) return;
      setState(() {
        _exportResult = result;
        _exportFailure = result.ok
            ? null
            : BundleFailure(
                'write_failed',
                bundleFailureText('write_failed'),
              );
      });
    } on BundleExportException catch (error) {
      // 内核的 fail-closed：staging 全部丢弃，正式目录不会有半截包。
      //
      // 诊断只记**码与片段条数**：`detail` 是 `;` 拼起来的路径清单（
      // `layout_incomplete` / `manifest_mismatch` / `forbidden_entry` 都是），
      // 原样进日志等于把用户目录结构写进日志（AGENTS §3.3 禁止路径）。
      AppLogger.instance.w(
        'bundle 导出被拒 code=${error.code} detailParts=${_detailPartCount(error.detail)}',
        tag: LogTag.db,
      );
      if (!mounted) return;
      setState(() {
        _exportFailure = BundleFailure(
          error.code,
          bundleFailureText(error.code),
        );
      });
    } on FileSystemException catch (error) {
      AppLogger.instance.w(
        'bundle 导出落盘失败 kind=${error.runtimeType}',
        tag: LogTag.db,
      );
      if (!mounted) return;
      setState(() {
        _exportFailure = BundleFailure(
          'write_failed',
          bundleFailureText('write_failed'),
        );
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _exportFailure = BundleFailure(
          'export_failed',
          bundleFailureText('export_failed'),
        );
      });
      AppLogger.instance.e(
        'bundle 导出未预期失败',
        tag: LogTag.db,
        error: error.runtimeType,
      );
    } finally {
      if (mounted) setState(() => _exporting = false);
      await _refreshCandidates();
    }
  }

  // -------------------------------------------------------------------------
  // 打开目录 / 分享（A4-②：把包交到用户手里）
  // -------------------------------------------------------------------------

  Future<void> _openExportDirectory() async {
    // **打开的是 `exports/` 而不是包目录本身**：用户要的是「我的包都在哪」，
    // 文件管理器落到某一条子目录里反而看不到同级的历史包。
    final FileOpenResult opened = await _opener.openDirectory(
      _exportsRoot.path,
      title: '导出目录',
    );
    if (!mounted) return;
    setState(() {
      _openNotice = opened.ok ? null : opened.message;
    });
    if (!opened.ok) {
      AppLogger.instance.w(
        '打开导出目录失败 code=${opened.code}',
        tag: LogTag.db,
      );
    }
  }

  Future<void> _shareExportBundle() async {
    final ExportResult? result = _exportResult;
    if (result == null) return;
    final FileOpenResult shared = await _opener.shareDirectory(
      result.bundleDir.path,
      title: p.basename(result.bundleDir.path),
    );
    if (!mounted) return;
    setState(() {
      _openNotice = shared.ok ? null : shared.message;
    });
    if (!shared.ok) {
      AppLogger.instance.w(
        '分享导出包失败 code=${shared.code}',
        tag: LogTag.db,
      );
    }
  }

  // -------------------------------------------------------------------------
  // 系统文件选择器 → inbox/ → 解压 → 成为候选包（A4-③）
  // -------------------------------------------------------------------------

  /// 走原生 `ACTION_OPEN_DOCUMENT` 选一个 zip，解到 `inbox/` 后把它列为候选。
  ///
  /// **为什么要解压**：bundle 是 36 条相对路径的目录（`manifest.yaml` +
  /// 三域 + 心智），导入器 `inspect(Directory)` 只吃目录。zip 是唯一能在
  /// 微信/邮件/网盘之间传递的容器，所以这里解一层。
  ///
  /// **失败码是闭集**：`pick_unavailable`（原生通道没接线）/ `pick_cancelled`
  /// （用户取消，不报错）/ `zip_invalid`（不是 zip 或包结构不对）/
  /// `zip_failed`（解压时磁盘满）。路径不进文案。
  Future<void> _pickBundleFromSystem() async {
    setState(() {
      _picking = true;
      _pickFailure = null;
    });
    try {
      final PickedBundleArchive picked = await _picker.pickZip();
      if (!mounted) return;
      if (picked.isCancelled) {
        setState(() => _picking = false);
        return;
      }
      if (!picked.ok) {
        setState(() {
          _pickFailure = BundleFailure(
            picked.code == BundlePickCode.unavailable
                ? 'pick_unavailable'
                : 'pick_failed',
            picked.message.isEmpty ? '这会儿没能选包' : picked.message,
          );
        });
        return;
      }
      final Directory? unpacked = await _extractBundleZip(
        File(picked.path),
        picked.name,
      );
      if (!mounted) return;
      if (unpacked == null) {
        setState(() {
          _pickFailure = BundleFailure(
            'zip_invalid',
            '这个文件不是有效的数据导入包，请确认选择的是本应用导出的压缩包。',
          );
        });
        return;
      }
      await _refreshCandidates();
      if (!mounted) return;
      setState(() {
        // **不写 `_selectedBundlePath`**：那个字段只服务 `exports/` 下拉，
        // 写进去就会让下拉的 `initialValue` 在 `items` 里落空（R2e 红屏）。
        _safBundlePath = unpacked.path;
        _plan = null;
        _applyResult = null;
        _importFailure = null;
        _pickFailure = null;
      });
    } finally {
      if (mounted) setState(() => _picking = false);
    }
  }

  /// 把 zip 解到 `inbox/extracted-<name>/`，返回含 `manifest.yaml` 的那一层。
  ///
  /// **防目录穿越**：包里出现 `../` 的条目直接判无效（导入包来自别的设备，
  /// 不能让它写到 `inbox/` 外面）。解出来的东西落在 `inbox/` 之下，
  /// 那是 `PartnerPaths` 里登记的产品数据根之一，不是自造路径。
  Future<Directory?> _extractBundleZip(File zip, String name) async {
    try {
      final List<int> bytes = await zip.readAsBytes();
      final Archive archive;
      try {
        archive = ZipDecoder().decodeBytes(bytes);
      } catch (error) {
        AppLogger.instance.w(
          '导入包解压失败 kind=${error.runtimeType}',
          tag: LogTag.db,
        );
        return null;
      }
      final String base = p
          .basenameWithoutExtension(name)
          .replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_');
      final Directory target = Directory(
        p.join(
          _inboxRoot.path,
          '${base.isEmpty ? 'bundle' : base}-'
              '${DateTime.now().microsecondsSinceEpoch}',
        ),
      );
      await target.create(recursive: true);
      for (final ArchiveFile entry in archive.files) {
        if (!entry.isFile) continue;
        final String rel = entry.name.replaceAll('\\', '/');
        if (rel.startsWith('/') || rel.split('/').contains('..')) {
          AppLogger.instance.w('导入包含非法条目（已拒绝整包）', tag: LogTag.db);
          return null;
        }
        final File out = File(p.joinAll(<String>[target.path, ...rel.split('/')]));
        await out.parent.create(recursive: true);
        await out.writeAsBytes(entry.content, flush: true);
      }
      // 包根可能多一层（`bundle.zip` 里是 `bundle-id/...`）：往下找 manifest。
      return _findBundleRoot(target);
    } on FileSystemException catch (error) {
      AppLogger.instance.w(
        '导入包解压写盘失败 kind=${error.runtimeType}',
        tag: LogTag.db,
      );
      return null;
    }
  }

  /// 在解出来的树里找 `manifest.yaml` 所在那一层（最多往下两层）。
  static Directory? _findBundleRoot(Directory root) {
    if (File(p.join(root.path, 'manifest.yaml')).existsSync()) return root;
    for (final FileSystemEntity child in root.listSync(followLinks: false)) {
      if (child is! Directory) continue;
      if (File(p.join(child.path, 'manifest.yaml')).existsSync()) return child;
    }
    return null;
  }

  // -------------------------------------------------------------------------
  // 导入（两阶段）
  // -------------------------------------------------------------------------

  Future<void> _runInspect() async {
    setState(() {
      _inspecting = true;
      _plan = null;
      _applyResult = null;
      _importFailure = null;
    });
    try {
      final ImportPlan plan = await _importer().inspect(_bundleDirForImport);
      if (!mounted) return;
      setState(() {
        if (plan.ok) {
          _plan = plan;
        } else {
          // 致命原因可能有多条：只展示前三条，其余计数见码本身。
          final String first = plan.fatalReasons.first;
          _importFailure = BundleFailure(
            first,
            '${bundleFailureText(first)}'
            '${plan.fatalReasons.length > 1 ? '（共 ${plan.fatalReasons.length} 项问题）' : ''}',
          );
        }
      });
    } on FileSystemException {
      if (!mounted) return;
      setState(() {
        _importFailure = BundleFailure(
          'manifest_missing',
          bundleFailureText('manifest_missing'),
        );
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _importFailure = BundleFailure(
          'inspect_failed',
          bundleFailureText('inspect_failed'),
        );
      });
      AppLogger.instance.e(
        'bundle inspect 未预期失败',
        tag: LogTag.db,
        error: error.runtimeType,
      );
    } finally {
      if (mounted) setState(() => _inspecting = false);
    }
  }

  Future<void> _runApply() async {
    final ImportPlan? plan = _plan;
    // **未确认前不写**：没有 plan 就没有确认卡，按钮本身也是 disabled 的。
    if (plan == null || !plan.ok) return;
    setState(() {
      _applying = true;
      _importFailure = null;
      _applyResult = null;
    });
    try {
      final ImportApplyReport report = await _importer().apply(plan);
      if (!mounted) return;
      setState(() {
        _applyResult = report;
        if (!report.ok) {
          _importFailure = BundleFailure(
            report.failures.isEmpty ? 'apply_failed' : report.failures.first,
            bundleFailureText(
              report.failures.isEmpty ? 'apply_failed' : report.failures.first,
              committedSteps: report.committedSteps,
            ),
          );
        }
        // 成功或失败都清掉提案：同一次确认只能用一次（§10.5.1 第 2 条），
        // 再导一次要重新 inspect——否则「重放」会变成第二次写入。
        _plan = null;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _importFailure = BundleFailure(
          'write_failed',
          bundleFailureText('write_failed'),
        );
      });
      AppLogger.instance.e(
        'bundle apply 未预期失败',
        tag: LogTag.db,
        error: error.runtimeType,
      );
    } finally {
      if (mounted) setState(() => _applying = false);
    }
  }

  /// 清除系统选择的包（R2e）。
  ///
  /// **只清 `_safBundlePath`**：下拉里那条兼容选择由用户自己改，不替用户清。
  /// 同时清掉上一次检查/导入的产物——包都换了，旧提案与旧结果没有意义，
  /// 留着会显示「检查结果」对应一个已经不存在的包。
  void _clearSafBundle() {
    setState(() {
      _safBundlePath = null;
      _plan = null;
      _applyResult = null;
      _importFailure = null;
    });
  }

  BundleImporter _importer() => BundleImporter(
    dataLayer: widget.dataLayer,
    domains: <String, DomainExecutor>{
      TaskDomainExecutor.domainKey: TaskDomainExecutor(
        database: widget.dataLayer.taskDatabase,
        clock: widget.clock,
      ),
      RecordDomainExecutor.domainKey: RecordDomainExecutor(
        database: widget.dataLayer.recordsDatabase,
        clock: widget.clock,
      ),
    },
    clock: widget.clock,
  );

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final TextTheme text = Theme.of(context).textTheme;
    return Scaffold(
      body: Column(
        children: <Widget>[
          AppTopBar(
            title: '导出与导入',
            leading: AppTopBarButton.back(context, liftSurface: true),
            liftMenuSurface: true,
            menuItems: <AppOverflowMenuItem>[
              AppOverflowMenuItem(
                icon: AppIcons.refresh,
                label: '刷新导出目录',
                onTap: _refreshCandidates,
              ),
            ],
          ),
          Expanded(
            child: ListView(
              padding: const EdgeInsets.all(AppSpacing.lg),
              children: <Widget>[
                // ---------------- 导出 ----------------
                const AppSectionTitle(
                  '导出到文件',
                  variant: AppSectionTitleVariant.accent,
                ),
                const SizedBox(height: AppSpacing.sm),
                Text(
                  '把任务、记录、文件与伙伴心智导出成一个包，写到本应用的导出目录。'
                  '重置引擎不会动这些数据，但导出的包是你换机与外部审计的唯一凭据。',
                  style: text.bodySmall?.copyWith(
                    color: tokens.textSecondary,
                  ),
                ),
                const SizedBox(height: AppSpacing.md),
                AppButton(
                  key: BundlePage.exportButton,
                  variant: AppButtonVariant.primary,
                  width: AppButtonWidth.fill,
                  icon: AppIcons.download,
                  label: _exporting ? '正在导出…' : '导出到文件',
                  onPressed: _exporting ? null : _runExport,
                ),
                if (_exporting) ...<Widget>[
                  const SizedBox(height: AppSpacing.md),
                  // **不用 `LinearProgressIndicator`**：不定进度条的动画永远
                  // 不停，`pumpAndSettle` 会一直等下去——那会让「导出成功」
                  // 这条判据在 widget 测试里不可测。一行静态文案同样表达
                  // 「正在导出」，且不制造一个永不静止的帧源。
                  Text(
                    '正在导出…（写入导出目录，完成前不会发布半个包）',
                    key: BundlePage.exportProgress,
                  ),
                ],
                if (_exportFailure != null) ...<Widget>[
                  const SizedBox(height: AppSpacing.md),
                  _FailureCard(failure: _exportFailure!),
                ],
                if (_exportResult != null) ...<Widget>[
                  const SizedBox(height: AppSpacing.md),
                  _ExportResultCard(
                    result: _exportResult!,
                    // **A4-②：包必须能被用户带走。** 两个动作都带 key，
                    // 单测断言 `onPressed != null`（不是「按钮在场」）。
                    onOpenDirectory: _openExportDirectory,
                    onShare: _shareExportBundle,
                    notice: _openNotice,
                  ),
                ],

                // ---------------- 导入 ----------------
                const SizedBox(height: AppSpacing.xl),
                const AppSectionTitle(
                  '从文件导入',
                  variant: AppSectionTitleVariant.accent,
                ),
                const SizedBox(height: AppSpacing.sm),
                Text(
                  '先检查、再确认，确认之前不写任何数据。'
                  '包可以从系统文件管理器里选（zip），也可以选本机导出目录里已有的包。',
                  style: text.bodySmall?.copyWith(
                    color: tokens.textSecondary,
                  ),
                ),
                const SizedBox(height: AppSpacing.md),
                // **A4-③：系统文件选择器**（`ACTION_OPEN_DOCUMENT` →
                // `inbox/` → 解压 → 成为候选）。别的设备导出的包只要拷进
                // 手机就能选，不必先设法塞进应用私有目录。
                AppButton(
                  key: BundlePage.pickBundleButton,
                  variant: AppButtonVariant.secondary,
                  width: AppButtonWidth.fill,
                  icon: AppIcons.folderOpen,
                  label: _picking ? '正在读取…' : '从系统选择导入包（zip）',
                  onPressed: _picking || _inspecting || _applying
                      ? null
                      : _pickBundleFromSystem,
                ),
                if (_pickFailure != null) ...<Widget>[
                  const SizedBox(height: AppSpacing.sm),
                  AppCard(
                    key: BundlePage.pickFailure,
                    inset: AppCardInset.compact,
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Icon(
                          AppIcons.error,
                          size: AppIconSize.sm,
                          color: Theme.of(context).colorScheme.error,
                        ),
                        const SizedBox(width: AppSpacing.sm),
                        Expanded(
                          child: Text(
                            _pickFailure!.message,
                            style: text.bodySmall?.copyWith(
                              color: Theme.of(context).colorScheme.error,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
                const SizedBox(height: AppSpacing.md),
                // **SAF 选的包不进下拉**（R2e）：它解压在 `inbox/`，而
                // `_refreshCandidates` 只枚举 `exports/`。塞进下拉的
                // `initialValue` 会命中「items 里恰好一个匹配 value」断言。
                if (_safBundlePath != null) ...<Widget>[
                  Row(
                    key: BundlePage.safSelection,
                    children: <Widget>[
                      Expanded(
                        child: Text(
                          '已选（系统选择）：'
                          '${p.basename(_safBundlePath!)}',
                          overflow: TextOverflow.ellipsis,
                          style: text.bodySmall,
                        ),
                      ),
                      const SizedBox(width: AppSpacing.sm),
                      AppButton(
                        key: BundlePage.safClearButton,
                        variant: AppButtonVariant.neutralText,
                        size: AppButtonSize.small,
                        label: '清除',
                        onPressed: _inspecting || _applying
                            ? null
                            : _clearSafBundle,
                      ),
                    ],
                  ),
                  const SizedBox(height: AppSpacing.sm),
                ],
                // **兼容路径保留**：用户已有的包还在 `exports/` 下，
                // 不能因为加了系统选择器就把这条下拉删掉。
                if (_candidates.isEmpty)
                  Text(
                    '导出目录里还没有可导入的包。先在上面导出一次，'
                    '或用上面的「从系统选择导入包」选一个 zip。',
                    key: BundlePage.bundleEmpty,
                    style: text.bodySmall?.copyWith(
                      color: tokens.textSecondary,
                    ),
                  )
                else
                  AppChoiceField<String>(
                    key: BundlePage.bundlePicker,
                    label: '选择导入包',
                    value: _selectedBundlePath,
                    options: {
                      for (final Directory dir in _candidates)
                        dir.path: p.basename(dir.path),
                    },
                    onChanged: _inspecting || _applying
                        ? null
                        : (String? value) => setState(() {
                            _selectedBundlePath = value;
                            _plan = null;
                            _applyResult = null;
                            _importFailure = null;
                          }),
                  ),
                const SizedBox(height: AppSpacing.md),
                AppButton(
                  key: BundlePage.inspectButton,
                  variant: AppButtonVariant.secondary,
                  width: AppButtonWidth.fill,
                  icon: AppIcons.search,
                  label: _inspecting ? '正在检查…' : '检查导入包',
                  // **判据是「两条来源里有任意一条」**：SAF 包与下拉里的
                  // exports 包都能检查，只看 `_selectedBundlePath` 会让
                  // 「系统选完包」的按钮永远 disabled。
                  onPressed: (_safBundlePath ?? _selectedBundlePath) == null ||
                          _inspecting
                      ? null
                      : _runInspect,
                ),
                if (_importFailure != null) ...<Widget>[
                  const SizedBox(height: AppSpacing.md),
                  _FailureCard(failure: _importFailure!),
                ],
                if (_plan != null) ...<Widget>[
                  const SizedBox(height: AppSpacing.md),
                  _InspectSummaryCard(plan: _plan!),
                  const SizedBox(height: AppSpacing.md),
                  Row(
                    children: <Widget>[
                      Expanded(
                        child: AppButton(
                          key: BundlePage.applyButton,
                          variant: AppButtonVariant.primary,
                          width: AppButtonWidth.fill,
                          // **计数口径**：`_plan.added` 已排除审计件
                          // （A4-④）。这里说的是「会写几项」，不是
                          // 「包里有多少个文件」。
                          label: _applying
                              ? '正在导入…'
                              : '确认导入（新增 ${_plan!.added} 项）',
                          onPressed: _applying ? null : _runApply,
                        ),
                      ),
                      const SizedBox(width: AppSpacing.sm),
                      Expanded(
                        child: AppButton(
                          variant: AppButtonVariant.neutral,
                          width: AppButtonWidth.fill,
                          label: '先不导入',
                          onPressed: _applying
                              ? null
                              : () => setState(() {
                                  _plan = null;
                                  _applyResult = null;
                                }),
                        ),
                      ),
                    ],
                  ),
                ],
                if (_applyResult != null) ...<Widget>[
                  const SizedBox(height: AppSpacing.md),
                  _ApplyResultCard(report: _applyResult!),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// 失败卡（稳定码 + 人话）。
class _FailureCard extends StatelessWidget {
  const _FailureCard({required this.failure});

  final BundleFailure failure;

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final Color errorColor = Theme.of(context).colorScheme.error;
    return AppCard(
      key: BundlePage.failure,
      inset: AppCardInset.compact,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Icon(
                AppIcons.error,
                size: AppIconSize.sm,
                color: errorColor,
              ),
              const SizedBox(width: AppSpacing.xs),
              Text(
                '没有完成',
                style: PartnerTypography.cardTitle(tokens, color: errorColor),
              ),
            ],
          ),
          const SizedBox(height: AppSpacing.xs),
          Text(failure.message),
          const SizedBox(height: AppSpacing.xs),
          Text(
            '错误码 ${failure.code}',
            style: PartnerTypography.monoNum(
              tokens.textSecondary,
              size: PartnerTypography.bodySmall,
              weight: FontWeight.w400,
            ),
          ),
        ],
      ),
    );
  }
}

/// 导出成功卡。
class _ExportResultCard extends StatelessWidget {
  const _ExportResultCard({
    required this.result,
    this.onOpenDirectory,
    this.onShare,
    this.notice,
  });

  final ExportResult result;

  /// 「打开目录」：`ACTION_VIEW` + FileProvider `content://`。
  final Future<void> Function()? onOpenDirectory;

  /// 「分享这个包」：目录打成 zip 后 `ACTION_SEND`。
  final Future<void> Function()? onShare;

  /// 上面两个动作失败时的一句话（成功时为 null）。
  final String? notice;

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final BundleManifest? manifest = result.manifest;
    final TextStyle monoPrimary = PartnerTypography.monoNum(
      tokens.textPrimary,
      size: PartnerTypography.bodySmall,
      weight: FontWeight.w400,
    );
    return AppCard(
      key: BundlePage.exportResult,
      inset: AppCardInset.compact,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(
            result.ok ? '导出完成' : '导出没有完成',
            style: PartnerTypography.cardTitle(tokens),
          ),
          const SizedBox(height: AppSpacing.xs),
          if (manifest != null) ...<Widget>[
            Text('包 ID：${manifest.bundleId}', style: monoPrimary),
            Text(
              '任务 ${manifest.domains.tasks} / 记录 ${manifest.domains.recordsTotal} / '
              '会话 ${manifest.domains.sessions}',
              style: monoPrimary,
            ),
            Text(
              '引擎会话：${_engineCoverageText(manifest.engineCoverage)}',
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                color: tokens.textPrimary,
              ),
            ),
          ],
          Text('文件 ${result.writtenPaths.length} 个', style: monoPrimary),
          const SizedBox(height: AppSpacing.xs),
          Text(
            '位置：${p.basename(result.bundleDir.path)}（在导出目录下）',
            style: PartnerTypography.monoNum(
              tokens.textSecondary,
              size: PartnerTypography.bodySmall,
              weight: FontWeight.w400,
            ),
          ),
          // **包必须能到用户手里**（A4-②）：只写一句「在导出目录下」，
          // 而那个目录在应用私有区、文件管理器进不去，等于把包藏起来。
          if (result.ok) ...<Widget>[
            const SizedBox(height: AppSpacing.sm),
            // 两个按钮各占半行：窄屏上并排也够点（触控目标 ≥48dp）。
            Row(
              children: <Widget>[
                Expanded(
                  child: AppButton(
                    key: BundlePage.openExportDirButton,
                    variant: AppButtonVariant.secondary,
                    width: AppButtonWidth.fill,
                    icon: AppIcons.folderOpen,
                    label: '打开目录',
                    onPressed: onOpenDirectory,
                  ),
                ),
                const SizedBox(width: AppSpacing.sm),
                Expanded(
                  child: AppButton(
                    key: BundlePage.shareExportBundleButton,
                    variant: AppButtonVariant.primary,
                    width: AppButtonWidth.fill,
                    icon: AppIcons.share,
                    label: '分享这个包',
                    onPressed: onShare,
                  ),
                ),
              ],
            ),
            if (notice != null) ...<Widget>[
              const SizedBox(height: AppSpacing.xs),
              Text(
                notice!,
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                  color: Theme.of(context).colorScheme.error,
                ),
              ),
            ],
          ],
        ],
      ),
    );
  }

  static String _engineCoverageText(String wire) => switch (wire) {
    'carried' => '已随包携带原文',
    'declined' => '本次没有选择携带（包内不含会话原文）',
    'unavailable' => '本机未连接电脑会话，未包含此项',
    _ => wire,
  };
}

/// inspect 的确认卡摘要（§10.5.1 第 1 条：这就是总确认卡）。
///
/// ## 为什么按域分列（A4-④）
///
/// 旧卡只有一行汇总「新增 7 / 相同 0 / 冲突 0」。那 7 项全是
/// `伙伴/audit/` 下的只读审计件——导入完成写 0 项、重导还是「新增 7」，
/// 三个数字互相矛盾。现在**每个域一行**，审计件单列并注明「只读参考，不写入」。
class _InspectSummaryCard extends StatelessWidget {
  const _InspectSummaryCard({required this.plan});

  static const double _domainLabelWidth = 84;

  final ImportPlan plan;

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final List<_DomainRow> rows = _domainRows(plan);
    final TextStyle monoPrimary = PartnerTypography.monoNum(
      tokens.textPrimary,
      size: PartnerTypography.bodySmall,
      weight: FontWeight.w400,
    );
    final TextStyle monoSecondary = PartnerTypography.monoNum(
      tokens.textSecondary,
      size: PartnerTypography.bodySmall,
      weight: FontWeight.w400,
    );
    return AppCard(
      key: BundlePage.inspectSummary,
      inset: AppCardInset.compact,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(
            '检查结果（还没有写入任何数据）',
            style: PartnerTypography.cardTitle(tokens),
          ),
          const SizedBox(height: AppSpacing.xs),
          for (final _DomainRow row in rows)
            Padding(
              // 行间距用令牌 `hairline`（契约 07 §7.1.1 D1：不得硬编尺寸）。
              padding: const EdgeInsets.only(top: AppSpacing.hairline),
              child: Row(
                children: <Widget>[
                  SizedBox(
                    width: _domainLabelWidth,
                    child: Text(
                      row.label,
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: tokens.textSecondary,
                      ),
                    ),
                  ),
                  Expanded(child: Text(row.text, style: monoPrimary)),
                ],
              ),
            ),
          const SizedBox(height: AppSpacing.xs),
          Text(
            '合计：新增 ${plan.added} / 相同 ${plan.duplicates} / '
            '冲突 ${plan.conflicts} / 拒绝 ${plan.rejected}',
            style: PartnerTypography.monoNum(
              tokens.textPrimary,
              size: PartnerTypography.bodySmall,
              weight: FontWeight.w600,
            ),
          ),
          Text('包 ID：${plan.bundleId}', style: monoSecondary),
          if (plan.auditOnlyCount > 0)
            Text(
              '系统诊断记录 ${plan.auditOnlyCount} 条仅保留为只读参考，不会改动你的业务数据',
              style: monoSecondary,
            ),
          if (plan.engineDegraded.isNotEmpty)
            Text(
              '电脑会话记录以兼容模式导入 ${plan.engineDegraded.length} 项（不影响任务与记忆导入）',
              style: monoSecondary,
            ),
          if (plan.conflicts > 0)
            Text(
              '冲突项不会自动覆盖：本机的版本是正本，包里的差异只作为可见差异列出。',
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                color: tokens.textSecondary,
              ),
            ),
        ],
      ),
    );
  }

  /// 逐域一行（任务 / 记录 / 文件 / 心智 / 会话 / 伙伴审计）。
  ///
  /// **措辞与合计行的分工**：逐域行说「将写入」，合计行说「新增」。
  /// 同一张卡里只出现一个「新增」，用户才不会把某一域的数当成总数。
  ///
  /// **文件行现在是普通域**：W3-2 之后 `文件/` 段有真实消费者
  /// （`ImportTarget.files`），所以它和任务/记录一样显示「将写入 N」。
  /// 唯一保留的例外是「原件不在包内」（`present: false`）的条目——
  /// 那些只迁元数据，计入「相同」不计入「新增」。
  static List<_DomainRow> _domainRows(ImportPlan plan) {
    int sumWhere(ImportTarget domain, Set<String> kinds, String field) {
      int total = 0;
      for (final ImportGroupResult g in plan.groups) {
        if (g.domain != domain) continue;
        for (final ImportItemVerdict item in g.items) {
          if (item.auditOnly || !kinds.contains(item.kind)) continue;
          final bool hit = switch (field) {
            'added' => item.verdict == ImportVerdict.added,
            'duplicate' => item.verdict == ImportVerdict.duplicate,
            _ => item.verdict == ImportVerdict.conflict,
          };
          if (hit) total += 1;
        }
      }
      return total;
    }

    // **逐域行的措辞**：说「将写入 N」而不是「新增 N」。
    // 理由有两条，都对用户重要：
    // 1. 这一行回答的问题是「这一域会写几条」，不是「包里多了几条」；
    // 2. 「新增」这个词只在一处出现（下面的合计行），确认卡的六个数字
    //    才有唯一的标题——六个「新增」并排会让用户不知道哪个是总数。
    String line(ImportTarget domain, Set<String> kinds) =>
        '将写入 ${sumWhere(domain, kinds, 'added')} · '
        '相同 ${sumWhere(domain, kinds, 'duplicate')} · '
        '冲突 ${sumWhere(domain, kinds, 'conflict')}';

    final int files = plan.manifest.domains.files;
    return <_DomainRow>[
      _DomainRow('任务', line(ImportTarget.task, const <String>{
        'task',
        'task_list',
        'task_group',
      })),
      _DomainRow('记录', line(ImportTarget.records, const <String>{'record'})),
      _DomainRow('心智', line(ImportTarget.partner, const <String>{'memory'})),
      _DomainRow('会话', line(ImportTarget.partner, const <String>{'session'})),
      _DomainRow(
        '文件',
        files == 0 ? '包内 0 件' : '将写入 $files 件（原件入热层，sha256 去重）',
      ),
      _DomainRow(
        '伙伴审计',
        plan.auditOnlyCount == 0
            ? '0 件'
            : '${plan.auditOnlyCount} 件 · 只读参考，不写入',
      ),
    ];
  }
}

/// 确认卡里的一行（域 + 计数文本）。
class _DomainRow {
  const _DomainRow(this.label, this.text);

  final String label;
  final String text;
}

/// apply 结果卡。
class _ApplyResultCard extends StatelessWidget {
  const _ApplyResultCard({required this.report});

  final ImportApplyReport report;

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final TextStyle monoSecondary = PartnerTypography.monoNum(
      tokens.textSecondary,
      size: PartnerTypography.bodySmall,
      weight: FontWeight.w400,
    );
    return AppCard(
      key: BundlePage.applyResult,
      inset: AppCardInset.compact,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(
            report.ok ? '导入完成' : '导入没有完成',
            style: PartnerTypography.cardTitle(tokens),
          ),
          const SizedBox(height: AppSpacing.xs),
          Text(
            '任务 ${report.tasksWritten} / 记录 ${report.recordsWritten} / '
            '心智 ${report.memoryWritten} / 会话 ${report.sessionsWritten}',
            style: PartnerTypography.monoNum(
              tokens.textPrimary,
              size: PartnerTypography.bodySmall,
              weight: FontWeight.w400,
            ),
          ),
          // **审计摘要与业务写入分开数**（A4-④）：这一行写的是「只读摘要
          // 写了几份」，不是「写了几条数据」——把它并进上面那行会让用户
          // 再一次看到「新增 N、写入 0」的矛盾。
          Text(
            '伙伴审计摘要 ${report.auditWritten} 份（只读参考，不写业务表）',
            style: monoSecondary,
          ),
          Text(
            '记忆整理进度推进 ${report.watermarkAdvanced} 条'
            '（导入不进水位的起点；0 是正确值）',
            style: monoSecondary,
          ),
        ],
      ),
    );
  }
}

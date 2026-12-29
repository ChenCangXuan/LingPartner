import 'package:flutter/foundation.dart' show kDebugMode;
import 'package:flutter/material.dart';

import '../app/log_panel.dart';
import '../app/on_demand_view_probe.dart';
import '../app/router_probe_panel.dart';
import '../app/update_panel.dart';
import '../core/config/keystore_secret_store.dart';
import '../core/config/router_settings.dart';
import '../core/extensions/context_extension.dart';
import '../core/theme/app_icon_size.dart';
import '../core/theme/app_spacing.dart';
import '../core/theme/partner_token_colors.dart';
import '../core/theme/partner_typography.dart';
import '../devtest/automation_keys.dart';
import '../business/notes/notes_workbench_controller.dart';
import '../business/record_repository.dart';
import '../services/file_library/file_storage_service.dart';
import '../services/file_library/original_image_cache.dart';
import '../data/partner_data_layer.dart';
import 'runtime/app_runtime_container.dart';
import '../ui/partner_conversation_page.dart';
import '../writechain/proposal_store.dart';
import '../writechain/write_chain.dart';
import 'file_library_list_page.dart';
import 'notes_workbench_page.dart';
import '../features/task/presentation/task_board_page.dart';
import 'persona_panel_page.dart';
import 'settings/settings_host.dart';
import 'settings/settings_index.dart';
import '../widgets/common/app_overflow_menu.dart';
import '../widgets/common/app_tap_target.dart';
import '../widgets/common/app_top_bar.dart';

import 'package:dshpartner/core/theme/app_icons.dart';
/// 包 00 阶段的唯一界面：开发自检台。
///
/// 它不是产品界面（产品界面从 06 在场包开始），存在的理由是让包 00 的四件事
/// 可以被人在模拟器上点一次、被 Agent 用 automation key 定位一次。
/// 因此这里只放**有判据的入口**，不放装饰性内容。
class DevHomePage extends StatelessWidget {
  const DevHomePage({super.key});

  @override
  Widget build(BuildContext context) {
    if (!kDebugMode) {
      return Scaffold(
        body: Column(
          children: <Widget>[
            AppTopBar(
              title: '开发自检台',
              leading: AppTopBarButton.back(context),
              menuItems: const <AppOverflowMenuItem>[],
            ),
            const Expanded(
              child: Center(child: Text('仅在开发调试模式下可用')),
            ),
          ],
        ),
      );
    }
    return Scaffold(
      key: AutomationKeys.home,
      // 顶栏走 `AppTopBar`（契约 08 §8.17.3）：开发台没有页面级动作，右槽仍保留
      // 那一个「更多」——隐藏它会让顶栏结构在页面之间跳动，也违反「右槽恒为
      // 一个更多」这条结构约束（`scripts/check_top_bar.py` 会拦裸 AppBar）。
      body: Column(
        children: <Widget>[
          AppTopBar(
            title: '开发自检台',
            leading: AppTopBarButton.back(context),
            menuItems: const <AppOverflowMenuItem>[],
          ),
          Expanded(
            child: ListView(
              padding: const EdgeInsets.all(AppSpacing.lg),
              children: [
                const _SectionTitle('本机日志与标记'),
                buildLogPanel(),
                const Divider(height: AppSpacing.xxl),
                const _SectionTitle('分发与自动更新'),
                buildUpdatePanel(),
                const Divider(height: AppSpacing.xxl),
                // 包 03 的可点入口：这条路径**不经过 DSH**，是 RW-1 的可验证面。
                const _SectionTitle('Router 自检（不经过 DSH）'),
                const _RouterProbeSection(),
                const Divider(height: AppSpacing.xxl),
                // 包 07 的可点入口：观察链路（V1 的三态呈现与总开关）。
                const _SectionTitle('观察（包 07）'),
                _ObservationEntry(),
                const Divider(height: AppSpacing.xxl),
                // 包 06 的可点入口：人格面板（G13/G14 的可验证面）。
                const _SectionTitle('人格面板（包 06）'),
                _PersonaPanelEntry(),
                const Divider(height: AppSpacing.xxl),
                // 包 08/09 的可点入口：按需视图容器（E6/E7 的可验证面）。
                // 迁入的 `OnDemandHtmlView` 此前零消费者——这个入口让它
                // 在设备上真渲染一次，顺便验证子资源拦截是否生效。
                const _SectionTitle('按需视图容器（E6/E7）'),
                const OnDemandViewProbe(),
                const Divider(height: AppSpacing.xxl),
                // 包 09 的可点入口：清单页（`12` §12.8.4）。
                const _SectionTitle('清单（包 09）'),
                const _TaskBoardEntry(),
                // 日历五视图（`12` §12.8.5）。
                const _CalendarEntry(),
                const Divider(height: AppSpacing.xxl),
                // 包 09 的可点入口：记录（笔记 + 资料库，`12` §12.8.6）。
                const _SectionTitle('记录（包 09）'),
                const _NotesEntry(),
                const _FileLibraryEntry(),
                const Divider(height: AppSpacing.xxl),
                // 常驻导航的第五项：设置与我的（`07` §7.15）。
                const _SectionTitle('设置与我的'),
                const _SettingsEntry(),
                const Divider(height: AppSpacing.xxl),
                // 伙伴对话（完整页）：轻量层的「展开完整对话」也走这里。
                const _SectionTitle('伙伴对话'),
                const _ConversationEntry(),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// 开发自检台统一入口行（替代裸 [ListTile] + Material 箭头）。
class _DevEntryRow extends StatelessWidget {
  const _DevEntryRow({
    super.key,
    required this.title,
    required this.subtitle,
    this.onTap,
  });

  final String title;
  final String subtitle;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final bool enabled = onTap != null;
    return AppTapTarget(
      onTap: onTap,
      borderRadius: BorderRadius.circular(context.shape.listItemRadius),
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.md,
          vertical: AppSpacing.md,
        ),
        child: Row(
          children: <Widget>[
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Text(
                    title,
                    style: TextStyle(
                      fontSize: PartnerTypography.bodyLarge,
                      fontWeight: FontWeight.w500,
                      color: enabled ? tokens.textPrimary : tokens.textTertiary,
                    ),
                  ),
                  const SizedBox(height: AppSpacing.xs),
                  Text(
                    subtitle,
                    style: TextStyle(
                      fontSize: PartnerTypography.bodySmall,
                      color: tokens.textSecondary,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: AppSpacing.sm),
            Icon(
              AppIcons.chevronRight,
              size: AppIconSize.sm,
              color: enabled ? tokens.textTertiary : tokens.dividerLine,
            ),
          ],
        ),
      ),
    );
  }
}

/// 资料库入口（契约 `12` §12.6.3；常驻五件之一）。
///
/// 与笔记入口同一处置：常驻导航结构归 11 收敛包，现在先挂在开发台上。
class _FileLibraryEntry extends StatelessWidget {
  const _FileLibraryEntry();

  @override
  Widget build(BuildContext context) {
    final PartnerDataLayer? layer = AppRuntimeContainer.instance.partnerDataLayer;
    return _DevEntryRow(
      title: '资料库',
      subtitle: layer == null
          ? '数据层未就绪'
          : '瀑布流双列、类型筛选、搜索、缩略图（源码级迁移）',
      onTap: layer == null
          ? null
          : () async {
              // 两个服务在打开时才创建（`create()` 要拿应用文档目录）。
              final OriginalImageCache cache =
                  await OriginalImageCache.create();
              final FileStorageService storage =
                  await FileStorageService.create();
              if (!context.mounted) return;
              await Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (BuildContext _) => FileLibraryListPage(
                    database: layer.recordsDatabase,
                    cache: cache,
                    storage: storage,
                  ),
                ),
              );
            },
    );
  }
}

/// 笔记工作台入口（契约 `12` §12.6.2；常驻五件之一）。
///
/// 与任务板入口同一处置：常驻导航结构归 11 收敛包，现在先挂在开发台上，
/// 让「笔记工作台」这一屏**现在就能被点一次、被截图对照**。
class _NotesEntry extends StatelessWidget {
  const _NotesEntry();

  @override
  Widget build(BuildContext context) {
    final PartnerDataLayer? layer = AppRuntimeContainer.instance.partnerDataLayer;
    return _DevEntryRow(
      title: '笔记',
      subtitle: layer == null
          ? '数据层未就绪'
          : '文件夹树、类型/kind 过滤、搜索、Markdown 阅读与编辑',
      onTap: layer == null
          ? null
          : () {
              Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (BuildContext _) => NotesWorkbenchPage(
                    repository: NotesWorkbenchRepository(
                      layer.recordsDatabase,
                    ),
                    recordRepository: RecordRepository(
                      database: layer.recordsDatabase,
                      writeChain: _devWriteChain(layer),
                    ),
                  ),
                ),
              );
            },
    );
  }
}

/// 任务板入口（契约 `12` §12.1、§12.8.1；验收 T16）。
///
/// **为什么入口在开发台**：§12.1 裁定「源码级迁移任务域整套界面」，
/// 而常驻路由表（§7.15）的五件里，「任务板」是一个完整页。
/// 包 09 阶段主界面的导航结构还没定型（归 11 收敛包），
/// 所以先挂在开发台上——这样 T16 的「对照截图一致」
/// **现在就能被点一次、被截图取证**，而不是等收敛包才有可验证面。
///
/// **2026-11-04 补两件事**：
/// 1. 传入**记录域库与伙伴域库**——迁入的任务表单（`task_sheet`）的
///    附件区与专注面板需要它们，不传时表单仍可用但两处显示「未接入」；
/// 2. 任务板 AppBar 上有**日历入口**（`CalendarPage`），七视图从那里进。
class _TaskBoardEntry extends StatelessWidget {
  const _TaskBoardEntry();

  @override
  Widget build(BuildContext context) {
    final PartnerDataLayer? layer = AppRuntimeContainer.instance.partnerDataLayer;
    return _DevEntryRow(
      title: '清单',
      subtitle: layer == null
          ? '数据层未就绪'
          : '分组胶囊、时间分桶、任务层级树、清单抽屉（`12` §12.8.4）',
      onTap: layer == null
          ? null
          : () {
              Navigator.of(context).push(
                MaterialPageRoute<void>(
                  // 2026-11-10：自研 `ChecklistPage` 已退役，开发台入口改指
                  // 迁入的 `TaskBoardPage`（依赖走 `ProviderScope`，
                  // 不在这里传 repository）。
                  builder: (BuildContext _) => const TaskBoardPage(),
                ),
              );
            },
    );
  }
}

/// 日历七视图入口（契约 `12` §12.11；验收 T16）。
///
/// **为什么单独一个入口**：日历是任务板的第二个视角（AppBar 上也能进），
/// 但 T16 的人工判据要求「七视图逐屏对照截图」。从开发台直进日历，
/// 截一次图就少一次「进任务板再点日历」的操作，且**首屏即日历**，
/// 不会混进任务板的视觉。
///
/// ## 2026-11-11：改指迁入版 `TaskBoardPage`（PLAN-004 W5）
///
/// 修前这里 new 一个 `TaskRepository` 再 push 自研的 `CalendarPage`
/// （`lib/app/calendar_page.dart`，business 树那套五视图）。产品主界面
/// （`home_shell` 的日历 tab）早在 2026-11-10 就切到了迁入版
/// `TaskBoardPage(initialView: 'month')`，只有开发台还留着旧页，
/// 于是同一个「日历」在设备上有**两套活的实现**——这正是 W5 要消掉的双源。
///
/// 现在两条路径同源：都走 `TaskBoardPage` + `initialView`。它靠
/// `ProviderScope`（`lib/app/app.dart` 唯一一处）取 provider，因此这里
/// **不再需要** 构造 repository，也不再需要 `_devWriteChain`。
class _CalendarEntry extends StatelessWidget {
  const _CalendarEntry();

  @override
  Widget build(BuildContext context) {
    final PartnerDataLayer? layer = AppRuntimeContainer.instance.partnerDataLayer;
    return _DevEntryRow(
      key: AutomationKeys.calendarOpen,
      title: '日历',
      subtitle: layer == null
          ? '数据层未就绪'
          : '七视图（日清单/日/三日/周时间轴/周宫格/月/年）+ 待排期（`12` §12.8.5）',
      onTap: layer == null
          ? null
          : () {
              Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (BuildContext _) =>
                      const TaskBoardPage(initialView: 'month'),
                ),
              );
            },
    );
  }
}

/// 人格面板入口（契约 `03` §3.7.4、`07` §7.6；验收 G13、G14）。
///
/// **为什么入口在开发台**：§3.7.4 说面板的视觉与交互归 `07` 章
/// （「轻点席位可查看当前活动或人格信息」）。但「轻点席位」这条路径
/// 需要席位组件承载，而席位在完整对话页里——包 06 阶段那一页还没有
/// 设置入口的结构（归 11 收敛包）。
///
/// 所以先挂在开发台上：这样 G13 的六件显示与 G14 的编辑入口
/// **现在就能被点一次、被截图取证**，而不是等收敛包才有可验证面。
class _PersonaPanelEntry extends StatelessWidget {
  const _PersonaPanelEntry();

  @override
  Widget build(BuildContext context) {
    return _DevEntryRow(
      title: '伙伴眼中的自己',
      subtitle: '每段的状态、版本、正文与依据（依据可点回原始记录）',
      onTap: () {
        final PartnerDataLayer? layer = AppRuntimeContainer.instance.partnerDataLayer;
        final String? personaKey = layer == null || layer.personaKeys.isEmpty
            ? null
            : layer.personaKeys.first;
        Navigator.of(context).push(
          MaterialPageRoute<void>(
            builder: (BuildContext _) => PersonaPanelPage(
              store: layer?.memoryStore,
              personaKey: personaKey,
            ),
          ),
        );
      },
    );
  }
}

/// 观察设置页入口。
///
/// **为什么入口在开发台而不是主界面**：观察是「可关闭的显式授权能力」，
/// 它的设置页属于设置面。包 07 阶段主界面还没有设置结构（那归 11 收敛包），
/// 所以先挂在开发台上——这样 V1 的三态呈现**现在就能被点一次、被截图取证**，
/// 而不是等到收敛包才有可验证面。
class _ObservationEntry extends StatelessWidget {
  const _ObservationEntry();

  @override
  Widget build(BuildContext context) {
    final bool ready = AppRuntimeContainer.instance.observationRuntime != null && AppRuntimeContainer.instance.observeBridge != null;
    return _DevEntryRow(
      key: AutomationKeys.observationOpen,
      title: '观察设置',
      subtitle: ready ? '服务连接 / 已授权 / 采样器在跑（三项分别显示）' : '观察运行时未起来',
      onTap: ready
          ? () {
              Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (BuildContext _) => SettingsHost(
                    settings: RouterSettings(secrets: KeystoreSecretStore()),
                    initialPage: SettingsPageId.observation,
                  ),
                ),
              );
            }
          : null,
    );
  }
}

/// 设置与我的入口（契约 `07` §7.15 常驻五件之五；`01` §1.6.2）。
///
/// **这一屏此前文件都不存在**——五件里缺的那一件。它现在承载的
/// 是「伙伴能不能说话」的开关：模型端点、模型 id、apiKey。
class _SettingsEntry extends StatelessWidget {
  const _SettingsEntry();

  @override
  Widget build(BuildContext context) {
    return _DevEntryRow(
      key: AutomationKeys.settingsStatus,
      title: '设置与我的',
      subtitle: '模型端点、模型 id、密钥（加密存储）；试连一次',
      onTap: () {
        Navigator.of(context).push(
          MaterialPageRoute<void>(
            builder: (BuildContext _) => SettingsHost(
              settings: RouterSettings(secrets: KeystoreSecretStore()),
            ),
          ),
        );
      },
    );
  }
}

/// 伙伴对话入口（完整页，`07` §7.6）。
///
/// **为什么挂在开发台上**：常驻导航结构归包 11 收敛（`11` §11.1.2）。
/// 但在那之前，这一屏必须可达——否则「展开完整对话」无处可去。
class _ConversationEntry extends StatelessWidget {
  const _ConversationEntry();

  @override
  Widget build(BuildContext context) {
    return _DevEntryRow(
      key: AutomationKeys.chatSend,
      title: '和伙伴说话',
      subtitle: '完整对话页（Markdown、确认卡、提案卡）',
      onTap: () {
        Navigator.of(context).push(
          MaterialPageRoute<void>(
            builder: (BuildContext _) => const PartnerConversationPage(),
          ),
        );
      },
    );
  }
}

/// Router 自检区（W4-D）：**只读装配登记处**，不装配。
///
/// ## 为什么这一层不再自己 `assemble`
///
/// 修前本区在 `initState` 里调 `RouterAssembler` 的 `assemble` 一次，把结果当构造
/// 参数递给面板，注释还写着「唯一的生产装配调用点在这一层」——**那句话是错的**：
/// 生产的装配点在轻量层提交入口（`main.dart`）与伙伴完整对话页
/// （`partner_conversation_page.dart`），本区那次是**第三份**装配，只供面板自己看。
///
/// 后果不是「多跑一次」，而是诊断面说的不是生产链路：本区那份少传了
/// `sessionWindow` / `backupPort`，于是 `foldUnavailableReason` 恒为
/// `no-backup-port`——真实链路可能装得好好的，面板却一直报缺线；反过来
/// 本区读到的配置若与生产那次不同，也会报出一个生产根本不存在的结论。
///
/// 契约 `04` §4.7.9 因此禁止自检面板消费自起的装配：诊断面按 `personaKey`
/// 读**该人格最近一次真的跑过一轮对话**的那份装配，并标出入口码。登记由
/// 生产入口在跑完一轮之后完成（`ProductionAssemblyLedger`），本区只把
/// `personaKey` 交给面板。
///
/// 本区于是不再需要 State：没有要等的异步结果，也没有要缓存的装配。
class _RouterProbeSection extends StatelessWidget {
  const _RouterProbeSection();

  @override
  Widget build(BuildContext context) => RouterProbePanel(
    // 人格键取数据层的真源；数据层未就绪时退回打包清单的同一份真源，
    // 不在本文件里另写一个字面量人格名。
    personaKey: AppRuntimeContainer.instance.partnerDataLayer?.personaKeys.first ?? kBundledPersonaKeys.first,
  );
}

/// 开发台的写链工厂（契约 `06:97`、裁定 D-1）。
///
/// 开发台入口各自 new 一个 `RecordRepository`（日历入口已改走 `ProviderScope` 内的 `TaskBoardPage`）；
/// 它们同样要经过写链执行器——**「开发台不是产品路径」不等于「可以绕过账本」**，
/// 否则开发期验出来的行为与交付行为不一致，验收证据就失去意义。
///
/// 返回的 `WriteChain` 每个入口建一个即可：开发台没有跨会话的写链身份需求。
WriteChain _devWriteChain(PartnerDataLayer layer) =>
    WriteChain(store: ProposalStore(db: layer.partnerDatabase));

class _SectionTitle extends StatelessWidget {
  const _SectionTitle(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: AppSpacing.sm),
      child: Text(text, style: Theme.of(context).textTheme.titleMedium),
    );
  }
}

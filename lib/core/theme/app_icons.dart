import 'package:flutter/widgets.dart';
import 'package:solar_icons/solar_icons.dart';

/// 成对语义图标（未选中线性 [outline] + 选中实心 [bold]）。
///
/// 严格保持编译期 `const IconData`（带 `@staticIconProvider`），
/// 保障 Release 构建 `--tree-shake-icons` 裁剪生效。
@immutable
class AppIconPair {
  const AppIconPair({required this.outline, required this.bold});

  /// 未选中 / 常态线性图标。
  final IconData outline;

  /// 选中 / 激活实心图标。
  final IconData bold;

  /// 按选中态解析最终字形。
  IconData resolve({required bool selected}) => selected ? bold : outline;
}

/// 全应用唯一语义图标字典（基于 Solar Icons 线性默认态）。
///
/// 业务代码一律通过本类与 [AppIconPairs] 取图，禁止直接依赖旧图标库
/// 或绕过本表直引 `SolarIconsOutline` / `SolarIconsBold`（由 `check_icon_system.py` 守护）。
abstract final class AppIcons {
  /// 底栏：清单
  static const IconData navChecklist = SolarIconsOutline.checklistMinimalistic;
  /// 底栏：日历
  static const IconData navCalendar = SolarIconsOutline.calendarMark;
  /// 底栏：伙伴对话
  static const IconData navConversation = SolarIconsOutline.chatRoundDots;
  /// 底栏：记录（笔记与资料库）
  static const IconData navRecords = SolarIconsOutline.notebookMinimalistic;
  /// 底栏：设置
  static const IconData navSettings = SolarIconsOutline.settings;
  /// 伙伴页：工作动态
  static const IconData partnerWorkline = SolarIconsOutline.checklist;
  /// 伙伴页：权限与拦截
  static const IconData partnerShield = SolarIconsOutline.shieldKeyhole;
  /// 伙伴页：电脑连接
  static const IconData partnerComputer = SolarIconsOutline.monitorSmartphone;
  /// 伙伴页：日记与时间轴
  static const IconData partnerDiary = SolarIconsOutline.book;
  /// 伙伴页：记忆档案
  static const IconData partnerArchive = SolarIconsOutline.bookBookmarkMinimalistic;
  /// 伙伴主页 / 角色形象
  static const IconData partnerHome = SolarIconsOutline.cat;
  /// 形象与人格设定
  static const IconData partnerPersona = SolarIconsOutline.heartAngle;
  /// AI 智能 / 思考 / 润色
  static const IconData aiSpark = SolarIconsOutline.starsMinimalistic;
  /// 大脑与模型
  static const IconData aiModel = SolarIconsOutline.cpuBolt;
  /// 记忆与成长
  static const IconData partnerMemory = SolarIconsOutline.bookBookmarkMinimalistic;
  /// 沟通与协同节奏
  static const IconData cadence = SolarIconsOutline.chatRoundLine;
  /// 远控工作台入口
  static const IconData remoteWorkbench = SolarIconsOutline.monitorSmartphone;
  /// 远程电脑主机
  static const IconData remoteHost = SolarIconsOutline.server2;
  /// 服务器与账号
  static const IconData remoteAccount = SolarIconsOutline.serverSquareCloud;
  /// 电脑端插件包
  static const IconData hostKit = SolarIconsOutline.boxMinimalistic;
  /// 终端与工作区
  static const IconData workspaceTerminal = SolarIconsOutline.programming;
  /// 电脑工具箱
  static const IconData toolbox = SolarIconsOutline.tuningSquare;
  /// 技能与扩展能力
  static const IconData skills = SolarIconsOutline.widget_5;
  /// 任务与汇报收件箱
  static const IconData taskInbox = SolarIconsOutline.inboxUnread;
  /// 审批确认
  static const IconData approval = SolarIconsOutline.clipboardCheck;
  /// 屏幕观察与拦截
  static const IconData observation = SolarIconsOutline.eye;
  /// 邮件与邮箱账号
  static const IconData mail = SolarIconsOutline.letter;
  /// 外观与调色板
  static const IconData appearance = SolarIconsOutline.paletteRound;
  /// 数据、存储与隐私
  static const IconData storage = SolarIconsOutline.database;
  /// 诊断、日志与排障
  static const IconData diagnostics = SolarIconsOutline.bugMinimalistic;
  /// 开发工具
  static const IconData devTools = SolarIconsOutline.codeSquare;
  /// 系统权限与安全
  static const IconData security = SolarIconsOutline.shieldCheck;
  /// 安全告警
  static const IconData securityAlert = SolarIconsOutline.shieldWarning;
  /// 权限关闭 / 受限
  static const IconData securityOff = SolarIconsOutline.shieldCross;
  /// PDF / 结构化文档
  static const IconData fileDoc = SolarIconsOutline.documentText;
  /// 纯文本 / Markdown
  static const IconData fileText = SolarIconsOutline.fileText;
  /// 通用文件
  static const IconData fileGeneric = SolarIconsOutline.file;
  /// 代码文件
  static const IconData fileCode = SolarIconsOutline.codeFile;
  /// 已校验文件
  static const IconData fileCheck = SolarIconsOutline.fileCheck;
  /// 改动 / 差异文件
  static const IconData fileDiff = SolarIconsOutline.documents;
  /// 表格 / 清单文件
  static const IconData fileSheet = SolarIconsOutline.billList;
  /// 图片
  static const IconData image = SolarIconsOutline.gallery;
  /// 图片加载失败
  static const IconData imageBroken = SolarIconsOutline.galleryRemove;
  /// 网页视图 / 联网
  static const IconData globe = SolarIconsOutline.global;
  /// 音频
  static const IconData audio = SolarIconsOutline.musicNote;
  /// 视频
  static const IconData video = SolarIconsOutline.videoFrame;
  /// 笔记
  static const IconData noteDoc = SolarIconsOutline.notesMinimalistic;
  /// 自绘无圈加号。24 dp 方框内的笔画长 14 dp、宽 1.6 dp，圆头。
  static const IconData add = IconData(0xe900, fontFamily: 'PartnerSymbols');

  /// 旧入口沿用相同的新增标记。
  static const IconData addCircle = add;
  /// 减少 / 折叠
  static const IconData minus = SolarIconsOutline.minusCircle;
  /// 关闭 / 清除
  static const IconData close = SolarIconsOutline.closeCircle;
  /// 方形关闭
  static const IconData closePlain = SolarIconsOutline.closeSquare;
  /// 勾选 / 确认
  static const IconData check = SolarIconsOutline.unread;
  /// 双勾 / 全部已读
  static const IconData checkDouble = SolarIconsOutline.verifiedCheck;
  /// 圆形完成
  static const IconData checkCircle = SolarIconsOutline.checkCircle;
  /// 方形已选
  static const IconData checkSquare = SolarIconsOutline.checkSquare;
  /// 未勾选圆圈
  static const IconData uncheckedCircle = SolarIconsOutline.record;
  /// 未勾选方框 / 停止块
  static const IconData uncheckedSquare = SolarIconsOutline.stop;
  /// 右箭头
  static const IconData chevronRight = SolarIconsOutline.altArrowRight;
  /// 左箭头
  static const IconData chevronLeft = SolarIconsOutline.altArrowLeft;
  /// 向下展开
  static const IconData chevronDown = SolarIconsOutline.altArrowDown;
  /// 向上收起
  static const IconData chevronUp = SolarIconsOutline.altArrowUp;
  /// 快速回顶
  static const IconData chevronsUp = SolarIconsOutline.doubleAltArrowUp;
  /// 上下排序切换
  static const IconData chevronsUpDown = SolarIconsOutline.roundSortVertical;
  /// 返回左箭头
  static const IconData arrowLeft = SolarIconsOutline.arrowLeft;
  /// 前进右箭头
  static const IconData arrowRight = SolarIconsOutline.arrowRight;
  /// 向上箭头
  static const IconData arrowUp = SolarIconsOutline.arrowUp;
  /// 向下箭头
  static const IconData arrowDown = SolarIconsOutline.arrowDown;
  /// 外跳箭头
  static const IconData arrowUpRight = SolarIconsOutline.arrowRightUp;
  /// 左上箭头
  static const IconData arrowUpLeft = SolarIconsOutline.arrowLeftUp;
  /// 双向切换
  static const IconData arrowLeftRight = SolarIconsOutline.transferHorizontal;
  /// 子项缩进 / 转发
  static const IconData cornerDownRight = SolarIconsOutline.forward_2;
  /// 回复 / 退回上级
  static const IconData cornerUpLeft = SolarIconsOutline.undoLeft;
  /// 向前跳
  static const IconData cornerUpRight = SolarIconsOutline.undoRight;
  /// 复制
  static const IconData copy = SolarIconsOutline.copy;
  /// 粘贴
  static const IconData paste = SolarIconsOutline.clipboardText;
  /// 编辑 / 修改
  static const IconData edit = SolarIconsOutline.pen;
  /// 新建 / 修订编辑
  static const IconData editSquare = SolarIconsOutline.penNewSquare;
  /// 擦除 / 清空
  static const IconData eraser = SolarIconsOutline.eraser;
  /// 删除
  static const IconData delete = SolarIconsOutline.trashBinTrash;
  /// 保存
  static const IconData save = SolarIconsOutline.diskette;
  /// 撤销
  static const IconData undo = SolarIconsOutline.undoLeftRound;
  /// 重做
  static const IconData redo = SolarIconsOutline.undoRightRound;
  /// 引用
  static const IconData quote = SolarIconsOutline.chatSquare;
  /// 选取文字
  static const IconData textSelect = SolarIconsOutline.text;
  /// 代码
  static const IconData code = SolarIconsOutline.code;
  /// 命令行 / 脚本
  static const IconData terminal = SolarIconsOutline.code2;
  /// 搜索
  static const IconData search = SolarIconsOutline.magnifier;
  /// 无搜索结果
  static const IconData searchEmpty = SolarIconsOutline.minimalisticMagnifier;
  /// 筛选
  static const IconData filter = SolarIconsOutline.filter;
  /// 清除筛选
  static const IconData filterClear = SolarIconsOutline.filters;
  /// 调节 / 参数
  static const IconData sliders = SolarIconsOutline.sliderMinimalisticHorizontal;
  /// 次级设置
  static const IconData settingsAlt = SolarIconsOutline.settingsMinimalistic;
  /// 更多操作
  static const IconData more = SolarIconsOutline.menuDots;
  /// 已选用轻悬浮表面的顶栏「更多」；普通菜单仍用 [more]。
  static const IconData topBarMore = SolarIconsBold.menuDots;
  /// 菜单抽屉
  static const IconData menu = SolarIconsOutline.hamburgerMenu;
  /// 网格视图
  static const IconData layoutGrid = SolarIconsOutline.widget_2;
  /// 列表
  static const IconData list = SolarIconsOutline.list;
  /// 核对清单
  static const IconData listChecks = SolarIconsOutline.checklist;
  /// 加入列表
  static const IconData listPlus = SolarIconsOutline.listArrowDown;
  /// 层级树列表
  static const IconData listTree = SolarIconsOutline.sortFromTopToBottom;
  /// 分层 / 分类组
  static const IconData layers = SolarIconsOutline.layersMinimalistic;
  /// 分栏视图
  static const IconData columns = SolarIconsOutline.sliderHorizontal;
  /// 分屏 / 拆分
  static const IconData split = SolarIconsOutline.sidebarMinimalistic;
  /// 左侧边栏
  static const IconData panelLeft = SolarIconsOutline.sidebar;
  /// 右侧边栏
  static const IconData panelRight = SolarIconsOutline.sidebarCode;
  /// 展开全屏
  static const IconData maximize = SolarIconsOutline.maximizeSquareMinimalistic;
  /// 拖拽排序手柄
  static const IconData grip = SolarIconsOutline.reorder;
  /// 对齐
  static const IconData alignJustify = SolarIconsOutline.alignHorizontalSpacing;
  /// 顶对齐
  static const IconData alignStart = SolarIconsOutline.alignTop;
  /// 底对齐
  static const IconData alignEnd = SolarIconsOutline.alignBottom;
  /// 日历
  static const IconData calendar = SolarIconsOutline.calendar;
  /// 日程完成
  static const IconData calendarCheck = SolarIconsOutline.calendarMark;
  /// 截止时间
  static const IconData calendarClock = SolarIconsOutline.calendarDate;
  /// 多日 / 周期
  static const IconData calendarDays = SolarIconsOutline.calendarMinimalistic;
  /// 新建日程
  static const IconData calendarPlus = SolarIconsOutline.calendarAdd;
  /// 日期范围
  static const IconData calendarRange = SolarIconsOutline.calendarSearch;
  /// 无日期
  static const IconData calendarOff = SolarIconsOutline.calendarMinimalistic;
  /// 时间 / 时钟
  static const IconData clock = SolarIconsOutline.clockCircle;
  /// 物理闹钟
  static const IconData alarm = SolarIconsOutline.alarm;
  /// 计时 / 专注
  static const IconData timer = SolarIconsOutline.stopwatch;
  /// 关闭计时
  static const IconData timerOff = SolarIconsOutline.alarmTurnOff;
  /// 等待 / 耗时
  static const IconData hourglass = SolarIconsOutline.hourglass;
  /// 历史记录
  static const IconData history = SolarIconsOutline.history;
  /// 重复 / 循环
  static const IconData repeat = SolarIconsOutline.repeat;
  /// 通知
  static const IconData bell = SolarIconsOutline.bell;
  /// 响铃提醒
  static const IconData bellRing = SolarIconsOutline.bellBing;
  /// 静音 / 免打扰
  static const IconData bellOff = SolarIconsOutline.bellOff;
  /// 浅色 / 白天
  static const IconData sun = SolarIconsOutline.sun2;
  /// 早间
  static const IconData sunrise = SolarIconsOutline.sunrise;
  /// 深色 / 夜间
  static const IconData moon = SolarIconsOutline.moon;
  /// 文件夹
  static const IconData folder = SolarIconsOutline.folder;
  /// 打开文件夹
  static const IconData folderOpen = SolarIconsOutline.folderOpen;
  /// 新建文件夹
  static const IconData folderPlus = SolarIconsOutline.addFolder;
  /// 工作区目录树
  static const IconData folderTree = SolarIconsOutline.folderWithFiles;
  /// 上级目录
  static const IconData folderUp = SolarIconsOutline.folderPathConnect;
  /// 目录不可用
  static const IconData folderOff = SolarIconsOutline.folderError;
  /// 归档
  static const IconData archive = SolarIconsOutline.archive;
  /// 取消归档
  static const IconData archiveRestore = SolarIconsOutline.archiveUp;
  /// 收件箱
  static const IconData inbox = SolarIconsOutline.inbox;
  /// 上传
  static const IconData upload = SolarIconsOutline.uploadMinimalistic;
  /// 下载
  static const IconData download = SolarIconsOutline.downloadMinimalistic;
  /// 分享
  static const IconData share = SolarIconsOutline.share;
  /// 外部打开
  static const IconData externalLink = SolarIconsOutline.squareShareLine;
  /// 附件
  static const IconData paperclip = SolarIconsOutline.paperclip;
  /// 发送
  static const IconData send = SolarIconsOutline.plain;
  /// 相机拍照
  static const IconData camera = SolarIconsOutline.camera;
  /// 扫码 / 识别
  static const IconData scan = SolarIconsOutline.scanner;
  /// 信息说明
  static const IconData info = SolarIconsOutline.infoCircle;
  /// 帮助 / 疑问
  static const IconData help = SolarIconsOutline.questionCircle;
  /// 警告
  static const IconData warning = SolarIconsOutline.dangerTriangle;
  /// 错误 / 异常
  static const IconData error = SolarIconsOutline.dangerCircle;
  /// 禁止 / 拦截
  static const IconData ban = SolarIconsOutline.forbiddenCircle;
  /// 进行中 / 焦点
  static const IconData circleDot = SolarIconsOutline.recordCircle;
  /// 已验证 / 可信
  static const IconData verified = SolarIconsOutline.verifiedCheck;
  /// 优先级旗标
  static const IconData flag = SolarIconsOutline.flag;
  /// 置顶
  static const IconData pin = SolarIconsOutline.pin;
  /// 取消置顶
  static const IconData pinOff = SolarIconsOutline.pinCircle;
  /// 收藏 / 星标
  static const IconData star = SolarIconsOutline.star;
  /// 取消星标
  static const IconData starOff = SolarIconsOutline.starAngle;
  /// 加入书签
  static const IconData bookmarkAdd = SolarIconsOutline.bookmarkCircle;
  /// 提示 / 建议
  static const IconData lightbulb = SolarIconsOutline.lightbulbMinimalistic;
  /// 目标
  static const IconData target = SolarIconsOutline.target;
  /// 定位
  static const IconData crosshair = SolarIconsOutline.compass;
  /// 电脑屏幕
  static const IconData monitor = SolarIconsOutline.monitor;
  /// 电脑离线
  static const IconData monitorOff = SolarIconsOutline.monitor;
  /// 手机设备
  static const IconData smartphone = SolarIconsOutline.smartphone;
  /// 投屏 / 后台虚拟屏
  static const IconData screenShare = SolarIconsOutline.screenShare;
  /// 云端
  static const IconData cloud = SolarIconsOutline.cloud;
  /// 离线 / 断网
  static const IconData cloudOff = SolarIconsOutline.cloudCross;
  /// 网络断开
  static const IconData wifiOff = SolarIconsOutline.wifiRouter;
  /// 连接 / 插件
  static const IconData plug = SolarIconsOutline.plugCircle;
  /// 断开连接
  static const IconData unplug = SolarIconsOutline.linkBroken;
  /// 链接
  static const IconData link = SolarIconsOutline.linkMinimalistic_2;
  /// 取消链接
  static const IconData unlink = SolarIconsOutline.linkBrokenMinimalistic;
  /// 路由器 / 转发
  static const IconData router = SolarIconsOutline.wifiRouterRound;
  /// 链路路径
  static const IconData route = SolarIconsOutline.routing2;
  /// 运行脉冲 / 活动
  static const IconData activity = SolarIconsOutline.pulse_2;
  /// 性能 / 用量仪表
  static const IconData gauge = SolarIconsOutline.speedometerMiddle;
  /// 统计图表
  static const IconData barChart = SolarIconsOutline.chart_2;
  /// 分支 / 父子血缘
  static const IconData gitBranch = SolarIconsOutline.branchingPathsUp;
  /// 提交节点
  static const IconData gitCommit = SolarIconsOutline.pointOnMap;
  /// 差异对比
  static const IconData gitCompare = SolarIconsOutline.transferVertical;
  /// 运行 / 播放
  static const IconData play = SolarIconsOutline.play;
  /// 暂停
  static const IconData pause = SolarIconsOutline.pause;
  /// 停止
  static const IconData stop = SolarIconsOutline.stopCircle;
  /// 刷新
  static const IconData refresh = SolarIconsOutline.refresh;
  /// 重试 / 重置
  static const IconData rotateCcw = SolarIconsOutline.restart;
  /// 加载中
  static const IconData loader = SolarIconsOutline.refreshCircle;
  /// 快捷 / 极速
  static const IconData zap = SolarIconsOutline.bolt;
  /// 锁定 / 加密
  static const IconData lock = SolarIconsOutline.lockKeyhole;
  /// 登录 / 接入
  static const IconData logIn = SolarIconsOutline.login_2;
  /// 登出 / 退出
  static const IconData logOut = SolarIconsOutline.logout_2;
  /// 隐藏 / 不可见
  static const IconData eyeOff = SolarIconsOutline.eyeClosed;
  /// 用户
  static const IconData user = SolarIconsOutline.user;
  /// 已认证用户
  static const IconData userCheck = SolarIconsOutline.userCheck;
  /// 多人 / 协作
  static const IconData users = SolarIconsOutline.usersGroupRounded;
  /// 无障碍能力
  static const IconData accessibility = SolarIconsOutline.accessibility;
  /// 身份指纹
  static const IconData fingerprint = SolarIconsOutline.keyMinimalistic;
  /// 本地存储
  static const IconData hardDrive = SolarIconsOutline.flashDrive;
  /// 插件扩展
  static const IconData puzzle = SolarIconsOutline.widgetAdd;
  /// 账单 / 凭证
  static const IconData receipt = SolarIconsOutline.bill;
  /// 自动清理 / 回收
  static const IconData recycle = SolarIconsOutline.restartCircle;
  /// 平衡 / 策略
  static const IconData scale = SolarIconsOutline.scale;
  /// 健康体检
  static const IconData stethoscope = SolarIconsOutline.stethoscope;
  /// 单条消息
  static const IconData message = SolarIconsOutline.chatLine;
  /// 多条会话
  static const IconData messages = SolarIconsOutline.chatRound;

  // --- 实心激活态（常用双态入口与勾选完成态）---
  /// 底栏：清单（实心选中态）
  static const IconData navChecklistBold = SolarIconsBold.checklistMinimalistic;
  /// 底栏：日历（实心选中态）
  static const IconData navCalendarBold = SolarIconsBold.calendarMark;
  /// 底栏：伙伴对话（实心选中态）
  static const IconData navConversationBold = SolarIconsBold.chatRoundDots;
  /// 底栏：记录（笔记与资料库）（实心选中态）
  static const IconData navRecordsBold = SolarIconsBold.notebookMinimalistic;
  /// 底栏：设置（实心选中态）
  static const IconData navSettingsBold = SolarIconsBold.settings;
  /// 伙伴页：工作动态（实心选中态）
  static const IconData partnerWorklineBold = SolarIconsBold.checklist;
  /// 伙伴页：权限与拦截（实心选中态）
  static const IconData partnerShieldBold = SolarIconsBold.shieldKeyhole;
  /// 伙伴页：电脑连接（实心选中态）
  static const IconData partnerComputerBold = SolarIconsBold.monitorSmartphone;
  /// 伙伴页：日记与时间轴（实心选中态）
  static const IconData partnerDiaryBold = SolarIconsBold.book;
  /// 伙伴页：记忆档案（实心选中态）
  static const IconData partnerArchiveBold = SolarIconsBold.bookBookmarkMinimalistic;
  /// 伙伴主页 / 角色形象（实心选中态）
  static const IconData partnerHomeBold = SolarIconsBold.cat;
  /// 形象与人格设定（实心选中态）
  static const IconData partnerPersonaBold = SolarIconsBold.heartAngle;
  /// AI 智能 / 思考 / 润色（实心选中态）
  static const IconData aiSparkBold = SolarIconsBold.starsMinimalistic;
  /// 记忆与成长（实心选中态）
  static const IconData partnerMemoryBold = SolarIconsBold.bookBookmarkMinimalistic;
  /// 任务与汇报收件箱（实心选中态）
  static const IconData taskInboxBold = SolarIconsBold.inboxUnread;
  /// 审批确认（实心选中态）
  static const IconData approvalBold = SolarIconsBold.clipboardCheck;
  /// 圆形完成（实心选中态）
  static const IconData checkCircleBold = SolarIconsBold.checkCircle;
  /// 方形已选（实心选中态）
  static const IconData checkSquareBold = SolarIconsBold.checkSquare;
  /// 响铃提醒（实心选中态）
  static const IconData bellRingBold = SolarIconsBold.bellBing;
  /// 优先级旗标（实心选中态）
  static const IconData flagBold = SolarIconsBold.flag;
  /// 置顶（实心选中态）
  static const IconData pinBold = SolarIconsBold.pin;
  /// 收藏 / 星标（实心选中态）
  static const IconData starBold = SolarIconsBold.star;
  /// 运行 / 播放（实心选中态）
  static const IconData playBold = SolarIconsBold.play;
  /// 暂停（实心选中态）
  static const IconData pauseBold = SolarIconsBold.pause;
  /// 停止（实心选中态）
  static const IconData stopBold = SolarIconsBold.stopCircle;
  /// 单横线收起 / 最小化
  static const IconData minimizeLine = SolarIconsOutline.minus;
  /// 语音朗读：自动播放关闭（常规喇叭线框）
  static const IconData readAloud = SolarIconsOutline.volumeLoud;
  /// 语音朗读：自动播放开启（常规喇叭实心）
  static const IconData readAloudActive = SolarIconsBold.volumeLoud;
  /// 语音朗读：已关闭（喇叭划掉）
  static const IconData readAloudOff = SolarIconsOutline.volumeCross;
}

/// 双态切换语义图标对（用于底栏导航、伙伴五键、标签与切换开关）。
abstract final class AppIconPairs {
  /// 底栏：清单
  static const AppIconPair navChecklist = AppIconPair(outline: SolarIconsOutline.checklistMinimalistic, bold: SolarIconsBold.checklistMinimalistic);
  /// 底栏：日历
  static const AppIconPair navCalendar = AppIconPair(outline: SolarIconsOutline.calendarMark, bold: SolarIconsBold.calendarMark);
  /// 底栏：伙伴对话
  static const AppIconPair navConversation = AppIconPair(outline: SolarIconsOutline.chatRoundDots, bold: SolarIconsBold.chatRoundDots);
  /// 底栏：记录（笔记与资料库）
  static const AppIconPair navRecords = AppIconPair(outline: SolarIconsOutline.notebookMinimalistic, bold: SolarIconsBold.notebookMinimalistic);
  /// 底栏：设置
  static const AppIconPair navSettings = AppIconPair(outline: SolarIconsOutline.settings, bold: SolarIconsBold.settings);
  /// 伙伴页：工作动态
  static const AppIconPair partnerWorkline = AppIconPair(outline: SolarIconsOutline.checklist, bold: SolarIconsBold.checklist);
  /// 伙伴页：权限与拦截
  static const AppIconPair partnerShield = AppIconPair(outline: SolarIconsOutline.shieldKeyhole, bold: SolarIconsBold.shieldKeyhole);
  /// 伙伴页：电脑连接
  static const AppIconPair partnerComputer = AppIconPair(outline: SolarIconsOutline.monitorSmartphone, bold: SolarIconsBold.monitorSmartphone);
  /// 伙伴页：日记与时间轴
  static const AppIconPair partnerDiary = AppIconPair(outline: SolarIconsOutline.book, bold: SolarIconsBold.book);
  /// 伙伴页：记忆档案
  static const AppIconPair partnerArchive = AppIconPair(outline: SolarIconsOutline.bookBookmarkMinimalistic, bold: SolarIconsBold.bookBookmarkMinimalistic);
  /// 伙伴主页 / 角色形象
  static const AppIconPair partnerHome = AppIconPair(outline: SolarIconsOutline.cat, bold: SolarIconsBold.cat);
  /// 形象与人格设定
  static const AppIconPair partnerPersona = AppIconPair(outline: SolarIconsOutline.heartAngle, bold: SolarIconsBold.heartAngle);
  /// AI 智能 / 思考 / 润色
  static const AppIconPair aiSpark = AppIconPair(outline: SolarIconsOutline.starsMinimalistic, bold: SolarIconsBold.starsMinimalistic);
  /// 记忆与成长
  static const AppIconPair partnerMemory = AppIconPair(outline: SolarIconsOutline.bookBookmarkMinimalistic, bold: SolarIconsBold.bookBookmarkMinimalistic);
  /// 远控工作台入口
  static const AppIconPair remoteWorkbench = AppIconPair(outline: SolarIconsOutline.monitorSmartphone, bold: SolarIconsBold.monitorSmartphone);
  /// 任务与汇报收件箱
  static const AppIconPair taskInbox = AppIconPair(outline: SolarIconsOutline.inboxUnread, bold: SolarIconsBold.inboxUnread);
  /// 审批确认
  static const AppIconPair approval = AppIconPair(outline: SolarIconsOutline.clipboardCheck, bold: SolarIconsBold.clipboardCheck);
  /// 圆形完成
  static const AppIconPair checkCircle = AppIconPair(outline: SolarIconsOutline.checkCircle, bold: SolarIconsBold.checkCircle);
  /// 方形已选
  static const AppIconPair checkSquare = AppIconPair(outline: SolarIconsOutline.checkSquare, bold: SolarIconsBold.checkSquare);
  /// 响铃提醒
  static const AppIconPair bellRing = AppIconPair(outline: SolarIconsOutline.bellBing, bold: SolarIconsBold.bellBing);
  /// 优先级旗标
  static const AppIconPair flag = AppIconPair(outline: SolarIconsOutline.flag, bold: SolarIconsBold.flag);
  /// 置顶
  static const AppIconPair pin = AppIconPair(outline: SolarIconsOutline.pin, bold: SolarIconsBold.pin);
  /// 收藏 / 星标
  static const AppIconPair star = AppIconPair(outline: SolarIconsOutline.star, bold: SolarIconsBold.star);
  /// 语音朗读（常规喇叭线框 / 实心）
  static const AppIconPair readAloud = AppIconPair(outline: SolarIconsOutline.volumeLoud, bold: SolarIconsBold.volumeLoud);
}

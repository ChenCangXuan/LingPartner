package com.dshpartner.dshpartner

import android.content.Context
import android.util.Log
import com.dshpartner.dshpartner.logging.NativeFileLogger
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.FlutterEngineCache
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugins.GeneratedPluginRegistrant

/**
 * 进程级 Flutter 引擎持有者（契约 `01` §1.9 的 K1）。
 *
 * ## 修前的事实
 *
 * `MainActivity` 是裸 `FlutterActivity`，全仓 `FlutterEngineCache` /
 * `setCachedEngineId` / `provideFlutterEngine` **零命中**。Flutter 的默认
 * 行为是「Activity 销毁 → 引擎销毁 → Dart isolate 消失」。
 *
 * 于是存在一个**稳定可达的空壳状态**：
 *
 * > 用户按返回键退出 App，前台服务让进程活着，
 * > **但 Dart 已经不在了**。此时原生轻量对话无后端（输入没人应答）、
 * > 锁屏 Activity 拿不到会话、呈现快照不再前进。
 *
 * 而 `PartnerHostService` 是 `specialUse` FGS——它活着，却托着一个
 * 已经死掉的 Dart。这正是契约 §1.9 要修的东西。
 *
 * ## 裁定（契约 §1.9 原文）
 *
 * > **Dart isolate 与 Activity 生命周期完全解耦，由壳自有 FGS 持有。**
 *
 * ## 实现要点
 *
 * 1. **唯一引擎**：本对象是进程内唯一创建 `FlutterEngine` 的地方。
 *    `MainActivity` 用 `withCachedEngine(ENGINE_ID)` attach 它，
 *    不再自己建（`§7.8.8`：不得同进程建第二个 FlutterEngine）。
 * 2. **谁持有**：`PartnerHostService`（FGS）在 `onCreate` 调 [ensure]。
 *    FGS 活着 → 引擎活着 → Dart isolate 活着。
 * 3. **Activity 销毁不销毁引擎**：`shouldDestroyEngineWithHost` 返回 false。
 * 4. **插件注册只做一次**：`GeneratedPluginRegistrant` 与壳自有通道
 *    都在这里注册，不在 `MainActivity.configureFlutterEngine` 里重复。
 *    （重复注册会让同一个 channel 有两个 handler，后者覆盖前者——
 *    表现是「某个通道时好时坏」，极难排查。）
 * 5. **失败 fail-closed**：引擎起不来就返回 null，调用方收起浮窗，
 *    不留「在线但无响应」的空壳（§1.11 fail-closed）。
 */
object PartnerEngineHolder {

    private const val TAG = "PartnerEngine"

    /**
     * 缓存 id。**必须与 `MainActivity` 的 `withCachedEngine` 参数一致**——
     * 两处写死同一个字面量是刻意的：它是跨进程边界的协议值，不是配置项。
     */
    const val ENGINE_ID = "partner-main-engine"

    @Volatile
    private var engine: FlutterEngine? = null

    @Volatile
    private var bootstrapped: Boolean = false

    /** 当前是否已持有活引擎（供原生侧判「Dart 在不在」）。 */
    val isAlive: Boolean
        get() = engine != null

    /** 取引擎（不创建）。`MainActivity` 的 `provideFlutterEngine` 用这个。 */
    fun peek(): FlutterEngine? = engine

    /**
     * 确保引擎存在并已启动 Dart。**幂等**：多次调用只建一次。
     *
     * 返回 null 表示创建失败（调用方必须 fail-closed）。
     */
    fun ensure(context: Context): FlutterEngine? {
        engine?.let { return it }
        synchronized(this) {
            engine?.let { return it }
            return try {
                val appContext = context.applicationContext
                // **不自建加载器预初始化**。引擎构造函数自己会向注入器取那一枚
                // 进程级加载器并完成初始化；这里若再 `FlutterLoader()` 跑一遍，
                // 原生库加载、Dart VM 初始化与资源解包会**整轮重复**（实测日志里
                // `loadLibrary` / `prefetchDefaultFontManager` / `init` 各出现
                // 「called more than once」），冷启动主线程被白白多占一整轮。
                //
                // 自动注册关闭：插件由下面显式注册一次。修前构造函数先自动注册一遍、
                // 这里再注册一遍，14 个插件被重复注册（同一通道两个 handler）。
                // 壳通道仍然只在下面这一处注册，cached engine 模式下不会丢。
                val created = FlutterEngine(appContext, null as Array<String>?, false)
                GeneratedPluginRegistrant.registerWith(created)
                registerShellChannels(created, appContext)
                // 启动 Dart 入口。空 entrypoint = 用 main()。
                created.dartExecutor.executeDartEntrypoint(
                    DartExecutor.DartEntrypoint.createDefault(),
                )
                // 放进缓存，让 Activity 能 attach。
                FlutterEngineCache.getInstance().put(ENGINE_ID, created)
                engine = created
                bootstrapped = true
                Log.i(TAG, "engine created and cached id=$ENGINE_ID")
                NativeFileLogger.logNative(appContext, TAG, "INFO", "engine_created id=$ENGINE_ID")
                created
            } catch (error: Throwable) {
                // **只记类型**（AGENTS §9：不把异常文本写进日志）。
                Log.e(TAG, "engine create failed type=${error.javaClass.simpleName}")
                NativeFileLogger.logNative(
                    context.applicationContext,
                    TAG,
                    "ERROR",
                    "engine_create_failed type=${error.javaClass.simpleName} at=${NativeFileLogger.formatStackFrames(error.stackTrace, 6)}",
                )
                null
            }
        }
    }

    /**
     * 注册壳自有通道。
     *
     * 从 `MainActivity.configureFlutterEngine` 原样搬来——**一行都没删**。
     * 搬家的理由：cached engine 模式下 `configureFlutterEngine` 不再被调用，
     * 留在那里等于通道全部消失。
     */
    private fun registerShellChannels(engine: FlutterEngine, appContext: Context) {
        val messenger: BinaryMessenger = engine.dartExecutor.binaryMessenger
        com.dshpartner.dshpartner.install.ApkInstallPlugin.register(engine)
        com.dshpartner.dshpartner.storage.StoragePlugin.register(engine)

        // 包 06：伙伴在场层。
        com.dshpartner.dshpartner.present.PartnerHostService.initContext(appContext)
        com.dshpartner.dshpartner.present.PresentBridge.register(messenger)
        com.dshpartner.dshpartner.present.QuickChatWake.register(messenger, appContext)
        com.dshpartner.dshpartner.present.PartnerHostChannel.register(messenger)
        com.dshpartner.dshpartner.present.OverlayControlChannel.register(messenger, com.dshpartner.dshpartner.present.PartnerHostService.OverlayControlController, appContext)

        // 包 06 第二波：应用内说话卡平台视图（Flutter 顶层根 Overlay 里的原生卡片）。
        //
        // 工厂必须挂在引擎上而不是 Activity 上：cached engine 模式下 configureFlutterEngine
        // 不再被调用，挂在 Activity 里的工厂会整段消失，Dart 侧只会收到 "view type not found"。
        com.dshpartner.dshpartner.present.SpeakCardPlatformView.register(messenger)
        engine.platformViewsController.registry.registerViewFactory(
            com.dshpartner.dshpartner.present.SpeakCardPlatformView.VIEW_TYPE,
            com.dshpartner.dshpartner.present.SpeakCardPlatformViewFactory(messenger),
        )

        // 包 09：任务提醒闹钟通道。
        com.dshpartner.dshpartner.present.TaskAlarmChannel.register(messenger)

        // 包 07：观察链路跨进程桥。
        com.dshpartner.dshpartner.observe.ObserveBridge.register(messenger, appContext)

        // 包 09：壳侧密钥通道。
        com.dshpartner.dshpartner.secure.SecureKeyChannel.register(messenger)
            .setContext(appContext)

        // 外观设置：系统启动器应用图标的真实切换。
        AppIconChannel.register(messenger, appContext)

        // 权限总览的事实与跳转通道（通知 / 无障碍读数 / 悬浮窗 / 精确闹钟 / 通知监听）。
        com.dshpartner.dshpartner.secure.PermissionBridge.register(messenger, appContext)

        com.dshpartner.dshpartner.sleep.SleepPreflightChannel.register(messenger, appContext)

        // 今晚安睡本机控制：计划、未接记录与恢复；两版一致，不依赖电脑或模型。
        com.dshpartner.dshpartner.sleep.NightSleepChannel.register(messenger, appContext)

        com.dshpartner.dshpartner.schedule.PhoneFlowAlarmChannel.register(messenger, appContext)
        com.dshpartner.dshpartner.schedule.PhoneScheduleChannel.register(messenger, appContext)

        // 远控在线退后台轻量唤醒保活通道。
        com.dshpartner.dshpartner.remote.RemoteBackgroundService.register(messenger, appContext)

        // 包 09：资料库「用其它应用打开」与文件选择器。
        com.dshpartner.dshpartner.share.FileOpenPlugin.register(engine)
        com.dshpartner.dshpartner.share.DocumentPickerPlugin.register(engine)

        // W4：原生 PDF 逐页渲染通道（dshpartner/pdf_pages）。
        com.dshpartner.dshpartner.pdf.PdfPagesPlugin.register(engine)

        // P1-7：原生音视频纹理播放与后台单飞首帧抽帧通道（dshpartner/media_playback）。
        com.dshpartner.dshpartner.media.MediaPlaybackPlugin.register(engine)

        // 波次 C：语音朗读通道（dshpartner/tts_audio）。云端 PCM 播放、离线 sherpa 合成、
        // 系统 TTS 三种引擎共用一条通道；离线能力在 x86_64 上如实报不可用。
        com.dshpartner.dshpartner.tts.TtsAudioPlugin.register(engine)

        // M2 手机 Worker 载体通道（契约 06 §6.3.1 载体表）。
        //
        // 这条通道与上面所有通道有一个本质区别：**它是双向的**。
        // 上面那些只接受 Dart 的调用；这一条在通知到达时还要反过来
        // 问 Dart「这条该折叠还是高亮」——原生只负责把通知取到，
        // 判定与历史全在 Dart（规则在 InterceptRuleStore、记录在
        // PhoneNotificationHub）。理由：两处各存一份规则，分歧只在
        // 「某条规则突然不生效」时才暴露，那种 bug 查起来最费时间。
        //
        // 所以这里注册时必须把 messenger 交给它：上行调用靠 messenger
        // 现造 MethodChannel，而不是缓存一个 MethodChannel 对象
        // （引擎重建后旧对象会静默失效）。
        com.dshpartner.dshpartner.phone.PhoneCarrierChannel.register(messenger, appContext)
        com.dshpartner.dshpartner.phone.PhoneControlChannel.register(messenger, appContext)
    }

    /**
     * 销毁引擎（只在进程真正退出或用户显式「停止伙伴」时调）。
     *
     * **不要**在 Activity `onDestroy` 调——那正是本类要修的 bug。
     */
    fun destroy() {
        synchronized(this) {
            engine?.let {
                FlutterEngineCache.getInstance().remove(ENGINE_ID)
                com.dshpartner.dshpartner.present.OverlayControlChannel.destroy()
                it.destroy()
                Log.i(TAG, "engine destroyed")
                NativeFileLogger.logNative(null, TAG, "INFO", "engine_destroyed")
            }
            engine = null
            bootstrapped = false
        }
    }
}

package com.dshpartner.dshpartner

import android.content.Intent
import androidx.annotation.VisibleForTesting
import com.dshpartner.dshpartner.automation.AutomationEventBridge
import com.dshpartner.dshpartner.present.PresentBridge
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine

/**
 * 应用主界面（契约 `01` §1.9 的 K1）。
 *
 * ## 2026-11-08 改成 cached engine
 *
 * 修前它是裸 `FlutterActivity`：Flutter 默认「Activity 销毁 → 引擎销毁 →
 * Dart isolate 消失」。而 `PartnerHostService`（specialUse FGS）让进程与
 * 窗口都还在——**于是用户看到宠物在屏幕上，点它却没反应**。
 * 这是契约 §1.11 明禁的「在线但无响应」空壳。
 *
 * 现在引擎由 `PartnerEngineHolder` 创建并缓存，`PartnerHostService`（FGS）
 * 在 `onCreate` 时确保它存在。本 Activity 只是 **attach** 那个引擎：
 * 退出 App 时引擎不销毁，Dart isolate 继续跑，原生轻量对话仍有后端。
 *
 * ## 为什么插件注册不在这里
 *
 * 修前 11 条壳通道都在 `configureFlutterEngine` 里注册。cached engine 模式下
 * **那个回调不再被调用**（引擎已存在，Activity 只 attach），于是通道会
 * 静默全部消失——不是编译错误，是「更新按钮点了没反应」这类不报错的发呆。
 *
 * 所以注册搬到 `PartnerEngineHolder.registerShellChannels`，与引擎创建同处。
 * 本方法保留只为「万一回退」时不留半成品。
 */
class MainActivity : FlutterActivity() {

    /**
     * 用缓存引擎，不新建。
     *
     * `ENGINE_ID` 与 `PartnerEngineHolder.ENGINE_ID` 必须字面量一致——
     * 它跨 Kotlin 两个类，是**协议值不是配置项**，故两处写死。
     */
    override fun getCachedEngineId(): String = PartnerEngineHolder.ENGINE_ID

    /**
     * **必须在 `super.onCreate` 之前确保引擎已在缓存里**。
     *
     * 为什么：`FlutterActivity.onCreate` → `delegate.onAttach` →
     * `setupFlutterEngine` 会按 `getCachedEngineId()` 去
     * `FlutterEngineCache.getInstance().get(id)` 取引擎。**取不到会直接抛**
     * （"Could not find cached FlutterEngine with id ..."），不是降级——
     * 那是启动即崩，而崩在 `onCreate` 里连日志都难取。
     *
     * 正常路径下引擎已由 `PartnerHostService`（FGS）建好。但存在两个时序：
     * 1. 用户直接点图标启动 App（FGS 还没起）—— 这时由本方法兜底创建；
     * 2. FGS 先起、App 后开 —— `ensure` 幂等，直接复用。
     *
     * **兜底创建不是「第二条持有路径」**：引擎始终由 `PartnerEngineHolder`
     * 唯一持有，本方法只是让它「先于 Activity 存在」。
     */
    override fun onCreate(savedInstanceState: android.os.Bundle?) {
        // 先登记实例：通道侧的 `moveToBackground` 要靠它拿 Activity。
        current = this
        // 注意：这里用 `this` 而不是 `applicationContext` 之外的东西——
        // `ensure` 内部会取 `applicationContext`，避免 Activity 泄漏。
        PartnerEngineHolder.ensure(this)
        try {
            val messenger = PartnerEngineHolder.peek()?.dartExecutor?.binaryMessenger
            if (messenger != null && !AutomationEventBridge.isRegistered) {
                AutomationEventBridge.register(messenger, applicationContext)
            }
        } catch (_: Throwable) {
        }
        super.onCreate(savedInstanceState)
    }

    /**
     * **退到后台**（不结束进程、不销毁引擎）。
     *
     * 调用点只有一个：一级页根部窗口内的第二次系统返回
     * （`lib/app/app_shell.dart` 的 `_handleSystemBack`）。用户裁定
     * （2026-11-11）的落点是后台而不是 finish——伙伴与远程连接挂在常驻引擎上
     * （契约 `07` §7.3.1），finish 会把它们一起带走。
     *
     * `moveTaskToBack(true)` 把整个任务移出前台，Activity 走 `onPause`/`onStop`
     * 但不 `onDestroy`；任务仍在最近任务里，回来是原样。
     */
    fun moveToBackground() {
        moveTaskToBack(true)
    }

    /**
     * **Activity 销毁不销毁引擎**（契约 §1.9 表格第三行）。
     *
     * 这是整个 K1 的核心开关。返回 true（默认）会让 Dart 随 Activity 一起死，
     * 那正是本类要修的 bug。
     */
    override fun shouldDestroyEngineWithHost(): Boolean = false

    /**
     * cached engine 模式下本回调不会被调用（引擎已存在）。
     *
     * 保留并显式调 `super` 是为了：如果将来有人把 `getCachedEngineId` 去掉，
     * 这里不会变成一个「看起来该有注册但什么都没有」的空壳——它会回到
     * Flutter 的默认行为，而默认行为至少是自洽的。
     *
     * **不要在这里加任何注册**：cached 模式下它们是死代码，加了会让人误以为
     * 通道在这注册（实际在 `PartnerEngineHolder`）。
     */
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
    }

    /**
     * 转发「选择目录」的结果给手机 Worker 载体通道（契约 06 §6.3.6）。
     *
     * 为什么必须由 Activity 转发：ACTION_OPEN_DOCUMENT_TREE 是**系统界面**，
     * 只能由 Activity 用 startActivityForResult 拉起，结果也只回到这个
     * Activity。而发起请求的是后台的载体通道（PhoneCarrierChannel），
     * 它拿不到 Activity 生命周期——所以这里做一次纯转发。
     *
     * 三个细节：
     *
     * 1. **先问载体通道认不认这个 requestCode**，认了才消费掉（返回 true）。
     *    不认识的交给 super，否则会吞掉 Flutter 插件自己的结果
     *    （文件选择器、图片选择器都走这条回调）。
     * 2. 用户取消时 data 为 null 且 resultCode != RESULT_OK——
     *    载体通道必须把这种情况报成「没有选择目录」，
     *    **不能报成成功也不能报成失败**：那是用户的正常决定。
     * 3. 不在这里做 takePersistableUriPermission：授权持久化属于
     *    SafStore，放在通道侧才能与「记住哪几棵树」写在同一个地方。
     */
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (com.dshpartner.dshpartner.phone.PhoneCarrierChannel.onActivityResult(
                requestCode,
                resultCode,
                data,
            )
        ) {
            return
        }
        super.onActivityResult(requestCode, resultCode, data)
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ) {
        if (com.dshpartner.dshpartner.secure.PermissionBridge.onRequestPermissionsResult(
                requestCode,
                permissions,
                grantResults,
            )
        ) {
            return
        }
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
    }

    override fun onStart() {
        super.onStart()
        com.dshpartner.dshpartner.remote.RemoteBackgroundService.onHostStarted(applicationContext)
        if (consumeEngineEvictionRecovery()) {
            PresentBridge.shared?.notifyQuickChatClosed()
            recreate()
        }
    }

    override fun onStop() {
        com.dshpartner.dshpartner.remote.RemoteBackgroundService.onHostStopped()
        super.onStop()
    }

    override fun detachFromFlutterEngine() {
        markEngineEvictedByQuickChat()
        super.detachFromFlutterEngine()
    }

    override fun onResume() {
        super.onResume()
        // 重建/回前台时刷新实例引用，避免持有一个已经销毁的旧 Activity。
        current = this
        inForeground = true
    }

    override fun onPause() {
        inForeground = false
        super.onPause()
    }

    /**
     * **不在这里 unregister 桥接**（2026-11-08 改）。
     *
     * 修前这里调 `PresentBridge.unregister()` + `ObserveBridge.unregister()`。
     * cached engine 模式下那是错的：Activity 退出但 Dart 还活着，unregister
     * 会让活着的 Dart 失去通道——比修前更糟（修前至少 Activity 和 Dart 一起死）。
     *
     * 改法：只在引擎真正销毁时 unregister，见 `PartnerEngineHolder.destroy()`。
     */
    override fun onDestroy() {
        // 先摘掉静态引用再 super：Activity 一销毁，通道就不该再拿到它。
        if (current === this) current = null
        super.onDestroy()
    }

    private val quickChatEviction = QuickChatEvictionState()

    @VisibleForTesting
    internal fun markEngineEvictedByQuickChat() {
        quickChatEviction.markEvicted()
    }

    @VisibleForTesting
    internal fun consumeEngineEvictionRecovery(): Boolean = quickChatEviction.consumeRecovery()

    companion object {
        @Volatile
        var inForeground: Boolean = false

        val isForeground: Boolean
            get() = inForeground

        /**
         * 当前存活的 Activity 实例（供通道调用）。
         *
         * **为什么需要它**：壳通道在 `PartnerEngineHolder.registerShellChannels`
         * 注册，与 Activity 实例无关；cached engine 模式下 Activity 可能反复
         * 重建，通道自己拿不到「现在这一个」。`onCreate`/`onResume` 赋值，
         * `onDestroy` 立即置空，不留悬空引用。
         */
        @Volatile
        var current: MainActivity? = null
    }
}

internal class QuickChatEvictionState {
    private var evicted: Boolean = false

    fun markEvicted() {
        evicted = true
    }

    fun consumeRecovery(): Boolean {
        if (!evicted) return false
        evicted = false
        return true
    }
}

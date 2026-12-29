package com.dshpartner.dshpartner.present

/**
 * 伙伴宿主服务的引擎引导闸门。
 *
 * 引擎引导是主线程上的重活（原生库加载、Dart VM 初始化、插件注册）。放在服务
 * 回调里会让回调迟迟不返回，所以回调只登记引导、立即返回，引擎延后到主线程
 * 下一轮建立，前台通知先落地。
 *
 * 三条保证：
 * 1. 服务回调里不建引擎，只登记一次延后引导；
 * 2. 多次回调只登记一条，不会建第二台引擎；
 * 3. 延后消息执行时服务若已销毁，不建引擎、不建浮窗（fail-closed）。
 *
 * 本类只做判定，不碰引擎、不碰窗口、不碰线程，因此在 JVM 单测里可以直接跑。
 */
internal class HostBootstrapGate {

    /** 回调入口与延后入口各自该做什么。 */
    enum class Action {
        /** 引擎已在，立即建浮窗。 */
        BUILD_OVERLAY,

        /** 引擎没起，登记一次延后引导（调用方负责投到主线程）。 */
        DEFER_BOOTSTRAP,

        /** 引擎没起且已经登记过延后引导，本次什么都不做。 */
        SKIP,

        /** 延后消息到点：现在建引擎。 */
        BOOTSTRAP_ENGINE,
    }

    /** 已登记但尚未执行的延后引导。 */
    private var deferredPending: Boolean = false

    /**
     * 服务回调入口（`onCreate` / `onStartCommand` / `onTaskRemoved`）。
     *
     * [engineAlive] 为真表示引擎已由别的入口（主界面或快聊）建好，可以直接建浮窗；
     * 为假时**只登记**，绝不在回调里同步建引擎。
     */
    fun onServiceCallback(engineAlive: Boolean, serviceAlive: Boolean): Action = when {
        !serviceAlive -> Action.SKIP
        engineAlive -> Action.BUILD_OVERLAY
        deferredPending -> Action.SKIP
        else -> {
            deferredPending = true
            Action.DEFER_BOOTSTRAP
        }
    }

    /**
     * 延后消息真正执行时调用。
     *
     * 登记标记在此处清掉：引导失败（引擎建不起来）后，下一次外部触发可以重新登记，
     * 不会因为一次失败就永久不再尝试。
     */
    fun onDeferredRun(serviceAlive: Boolean): Action {
        deferredPending = false
        return if (serviceAlive) Action.BOOTSTRAP_ENGINE else Action.SKIP
    }
}

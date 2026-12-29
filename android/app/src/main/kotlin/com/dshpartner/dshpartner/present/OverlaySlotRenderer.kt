package com.dshpartner.dshpartner.present

import android.animation.Animator
import android.animation.AnimatorListenerAdapter
import android.animation.ValueAnimator
import android.os.Handler
import android.os.Looper
import android.view.View

/**
 * `showSlot` 的执行判据（批 IDLE-IMPL 第 4 步）。
 *
 * ## 为什么单独抽出来
 *
 * `PartnerOverlayWindow` 的构造函数要 `Context` + `WindowManager`，内部还
 * 直接 `new Handler(Looper.getMainLooper())`；本机 gradle 缓存里没有 Robolectric，
 * android.jar 的桩一碰就抛 `Stub!`，所以**窗口类在 JVM 单测里造不出来**（同一
 * 取舍已由 `SpanPlaybackPolicy` / `SafTreeLedger` 先例确立）。可判定的部分
 * 抽成纯函数放在这里，窗口那几行（取消定时器 / 停动图 / 换图）由它决定分叉。
 *
 * ## `schedulesRestore` 恒 false 是这条命令的定义
 *
 * 「回到槽」的语义是**停在这个槽上**。它一旦排回槽定时器，几秒后那次
 * `applySlotImage` 会把画面按快照再打一遍，屏上闪一下；而待机槽本来就是循环
 * 动画，闪一下的代价比静止大。`playExtra` 保持原样（它必须排，见 `07` §7.5）。
 */
internal object SlotLoopPolicy {

    /** 动画成功挂上时的日志前缀（窗口与单测共用，避免两处写字面量）。 */
    const val LOG_LOOP_SHOWN = "slot loop shown"

    /** 动画没挂上、走降级时的日志前缀。 */
    const val LOG_UNAVAILABLE = "slot loop unavailable"

    /** 一次 `showSlot` 的执行计划（纯值，供实现分叉与单测断言）。 */
    internal class Plan(
        val showsLoop: Boolean,
        val showsStaticFrame: Boolean,
        val keepsLastFrame: Boolean,
        val schedulesRestore: Boolean,
    )

    /** 动画路径有效才去 `play`；空串与 null 同义，直接进降级。 */
    fun attemptsLoop(animPath: String?): Boolean = !animPath.isNullOrBlank()

    /** 降级挡位：路径非空**且**真的解出了图才换静态帧。 */
    fun showsStaticFrame(stillPath: String?, decoded: Boolean): Boolean =
        !stillPath.isNullOrBlank() && decoded

    /**
     * 算出执行计划。
     *
     * 三档互斥且穷尽：挂循环动画 → 挂静态帧 → 保持最后一帧。
     * 后两档都**不动** `petView` 的图为前提（保持最后一帧是「什么都不做」，
     * 不是「设 null」）；`schedulesRestore` 在任何一档都恒 false。
     */
    fun plan(
        animPath: String?,
        animPlayed: Boolean = true,
        stillPath: String? = null,
        stillDecoded: Boolean = false,
    ): Plan {
        val loop = attemptsLoop(animPath) && animPlayed
        val still = !loop && showsStaticFrame(stillPath, stillDecoded)
        return Plan(
            showsLoop = loop,
            showsStaticFrame = still,
            keepsLastFrame = !loop && !still,
            // 恒 false：见类注释。写进计划而不是散在调用点，单测才能钉住它。
            schedulesRestore = false,
        )
    }
}

/**
 * 交接动画对（契约 `07` §7.3.4；S5）。
 *
 * **两段式，不是位移**：源表面「起跳 → 坠出」，目标表面「弹出 → 落下 → 落定」。
 * 起点到终点之间不画路径、不设中间形象——理由是位移时长随距离变化不可控，
 * 而两段式时长固定。
 *
 * **顺序纪律 H1–H4**（缺一即退化成空档闪烁）：
 * - H1 目标表面先就绪，源表面再消失；
 * - H2 任一时刻可见形象数 ≤ 1；
 * - H3 出现动画从目标位置附近开始，不从屏幕外飞入；
 * - H4 同一帧快照、同一槽位、同一尺寸基准贯穿两半段。
 *
 * 时长与曲线**必须来自设计令牌**（§7.1.1 D1/D3），不得在调用点写字面量。
 * 这里的常量是「令牌尚未迁移到 Kotlin」时的唯一占位处，迁移后删除。
 */
internal object HandoffAnimation {
    const val TAKEOFF_MILLIS = 140L
    const val FALL_OUT_MILLIS = 220L
    const val POP_UP_MILLIS = 260L
    const val SETTLE_MILLIS = 160L
    const val OVERSHOOT = 1.06f

    /**
     * H1 的就绪门。
     *
     * **只有目标表面首帧提交后**才允许源表面消失。超时则源表面不消失、
     * 按 §7.3.6 分支 1 回落（通知），不得靠「先消失等一下」掩盖。
     */
    class ReadinessGate(
        private val timeoutMillis: Long = 800L,
        private val onTimeout: () -> Unit,
    ) {
        private var ready = false
        private var fired = false
        private val handler = Handler(Looper.getMainLooper())
        private val timeoutRunnable = Runnable {
            if (!ready && !fired) {
                fired = true
                onTimeout()
            }
        }

        fun start() {
            handler.postDelayed(timeoutRunnable, timeoutMillis)
        }

        /** 目标表面首帧已提交。 */
        fun markReady() {
            ready = true
            handler.removeCallbacks(timeoutRunnable)
        }

        /** 是否允许源表面消失。 */
        fun mayHideSource(): Boolean = ready

        fun cancel() {
            handler.removeCallbacks(timeoutRunnable)
        }
    }

    /**
     * H2 的守卫：任一时刻可见形象数 ≤ 1。
     *
     * 这是纯计数，不涉及动画——它拦的是「两段式并行写错」的形态。
     */
    class VisibleCounter {
        private var count = 0

        fun acquire(): Boolean {
            if (count > 0) return false
            count = 1
            return true
        }

        fun release() {
            count = 0
        }

        val visible: Int get() = count
    }

    /** 播放「起跳 → 坠出」：末帧完全不可见。 */
    fun playDeparture(view: View, onEnd: () -> Unit) {
        val takeoff = ValueAnimator.ofFloat(0f, -0.08f).apply {
            duration = TAKEOFF_MILLIS
            addUpdateListener { anim ->
                view.translationY = (anim.animatedValue as Float) * view.height
            }
        }
        takeoff.addListener(object : AnimatorListenerAdapter() {
            override fun onAnimationEnd(animation: Animator) {
                val fall = ValueAnimator.ofFloat(-0.08f, 1.2f).apply {
                    duration = FALL_OUT_MILLIS
                    addUpdateListener { anim ->
                        view.translationY = (anim.animatedValue as Float) * view.height
                        view.alpha = 1f - ((anim.animatedValue as Float) + 0.08f) / 1.28f
                    }
                }
                fall.addListener(object : AnimatorListenerAdapter() {
                    override fun onAnimationEnd(animation: Animator) {
                        view.visibility = View.INVISIBLE
                        view.translationY = 0f
                        view.alpha = 1f
                        onEnd()
                    }
                })
                fall.start()
            }
        })
        takeoff.start()
    }

    /** 播放「弹出 → 落下 → 落定」：**从目标位置附近开始，不从屏幕外飞入**（H3）。 */
    fun playArrival(view: View, onEnd: () -> Unit) {
        view.visibility = View.VISIBLE
        view.scaleX = 0.72f
        view.scaleY = 0.72f
        view.alpha = 0.85f
        val pop = ValueAnimator.ofFloat(0.72f, OVERSHOOT).apply {
            duration = POP_UP_MILLIS
            addUpdateListener { anim ->
                val v = anim.animatedValue as Float
                view.scaleX = v
                view.scaleY = v
                view.alpha = 1f
            }
        }
        pop.addListener(object : AnimatorListenerAdapter() {
            override fun onAnimationEnd(animation: Animator) {
                val settle = ValueAnimator.ofFloat(OVERSHOOT, 1f).apply {
                    duration = SETTLE_MILLIS
                    addUpdateListener { anim ->
                        val v = anim.animatedValue as Float
                        view.scaleX = v
                        view.scaleY = v
                    }
                }
                settle.addListener(object : AnimatorListenerAdapter() {
                    override fun onAnimationEnd(animation: Animator) = onEnd()
                })
                settle.start()
            }
        })
        pop.start()
    }
}

internal object CrossFadePolicy {
    fun durationMs(fadeMs: Int): Int = fadeMs.coerceAtLeast(0)
    fun shouldFade(fadeMs: Int): Boolean = fadeMs > 0
}

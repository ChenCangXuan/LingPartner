package com.dshpartner.dshpartner.phone

import android.app.Activity
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.util.TypedValue
import android.view.Gravity
import android.widget.Button
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.TextView
import java.util.concurrent.CountDownLatch

/**
 * 交还手机（契约 06 §6.5.2 的 handoff，唯一需要用户当场决定的动作）。
 *
 * ## 为什么是独立 Activity 而不是弹窗
 *
 * handoff 的语义是「这一步只能你自己来」：登录、验证码、支付、发送、删除，
 * 以及模型自己没把握的操作。这些场景里用户**必须真的看到屏幕**才能操作，
 * 所以要把前台让出去，而不是在伙伴浮窗上盖一层卡片——浮窗不挡系统界面，
 * 用户去操作别的 App 时它还在那儿，回来就分不清「我刚点的是谁」。
 *
 * ## 状态只有三个，由谁写谁负责
 *
 * `continued` / `stopped` / `timeout`（契约闭集）。三个都由本类写进
 * [lastState]，调用方（[A11yDriver.handoff]）只读不写——它那边的 latch 只负责
 * 「等到了没有」，不负责判定等到了什么。两处都判会出现「按钮点了但回的是 timeout」。
 *
 * ## 超时由本类自己收
 *
 * 调用方等 `timeoutMinutes` 分钟就返回，但它没法把界面关掉（它没有 Activity）。
 * 如果只靠调用方超时，用户回来会看到一个永远不走的对话框，而且那个对话框
 * 属于一次已经结束的任务。所以这里也挂一个同长的定时器，到点自己按 timeout
 * 关闭。
 */
class HandoffActivity : Activity() {

    private var settled = false
    private val handler = Handler(Looper.getMainLooper())
    private val timeoutTask = Runnable { settle("timeout") }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)

        val reason = intent?.getStringExtra(EXTRA_REASON) ?: ""
        val action = intent?.getStringExtra(EXTRA_ACTION) ?: "uncertain"
        val minutes = intent?.getIntExtra(EXTRA_TIMEOUT_MINUTES, 10) ?: 10

        setContentView(buildContent(reason, action))

        handler.postDelayed(timeoutTask, minutes.coerceIn(1, 10) * 60_000L)
    }

    private fun buildContent(reason: String, action: String): ScrollView {
        val padding = dp(24)
        val column = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(padding, padding, padding, padding)
            gravity = Gravity.CENTER_HORIZONTAL
        }

        column.addView(
            TextView(this).apply {
                text = "需要你来操作"
                setTextSize(TypedValue.COMPLEX_UNIT_SP, 22f)
            },
        )
        column.addView(
            TextView(this).apply {
                text = actionLabel(action)
                setTextSize(TypedValue.COMPLEX_UNIT_SP, 15f)
                setPadding(0, dp(12), 0, 0)
            },
        )
        if (reason.isNotEmpty()) {
            column.addView(
                TextView(this).apply {
                    text = reason
                    setTextSize(TypedValue.COMPLEX_UNIT_SP, 15f)
                    setPadding(0, dp(12), 0, 0)
                },
            )
        }
        column.addView(
            TextView(this).apply {
                text = "做完后点「继续」，我接着往下走；不想继续就点「停止」。"
                setTextSize(TypedValue.COMPLEX_UNIT_SP, 13f)
                setPadding(0, dp(20), 0, 0)
            },
        )

        val row = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            setPadding(0, dp(24), 0, 0)
            gravity = Gravity.CENTER
        }
        row.addView(
            Button(this).apply {
                text = "继续"
                setOnClickListener { settle("continued") }
            },
        )
        row.addView(
            Button(this).apply {
                text = "停止"
                setOnClickListener { settle("stopped") }
            },
        )
        column.addView(row)

        return ScrollView(this).apply { addView(column) }
    }

    private fun actionLabel(action: String): String = when (action) {
        "login" -> "请完成登录"
        "verification_code" -> "请输入验证码"
        "payment" -> "请完成支付"
        "send" -> "请确认是否发送"
        "delete" -> "请确认是否删除"
        else -> "请确认这一步怎么做"
    }

    private fun settle(state: String) {
        if (settled) return
        settled = true
        lastState = state
        handler.removeCallbacks(timeoutTask)
        pending?.countDown()
        finish()
    }

    /**
     * 用户按了系统返回：等同于「停止」。
     *
     * 不能当 timeout：他明确表达了「不继续」，而 timeout 的语义是「他一直没回来」。
     * 两者在报告里要能分开看，否则「用户拒绝」会被记成「没人管」。
     */
    @Deprecated("Android 13+ 用 OnBackInvokedCallback，本 Activity 只需兼容到此")
    override fun onBackPressed() {
        settle("stopped")
    }

    override fun onDestroy() {
        if (!settled) {
            settled = true
            lastState = "stopped"
            handler.removeCallbacks(timeoutTask)
            pending?.countDown()
        }
        super.onDestroy()
    }

    private fun dp(value: Int): Int = (value * resources.displayMetrics.density).toInt()

    companion object {
        const val EXTRA_REASON = "reason"
        const val EXTRA_ACTION = "action"
        const val EXTRA_TIMEOUT_MINUTES = "timeoutMinutes"

        @Volatile
        private var pending: CountDownLatch? = null

        @Volatile
        var lastState: String? = null
            private set

        /**
         * 预备一次等待，返回给调用方阻塞。
         *
         * 必须在 `startActivity` **之前**调用：Activity 可能在下一帧就创建并
         * 立刻 settle（用户手快，或界面直接被系统拒掉），那时 latch 还没建立
         * 就会丢一次 countDown，调用方白等满十分钟。
         */
        fun arm(): CountDownLatch {
            lastState = null
            val latch = CountDownLatch(1)
            pending = latch
            return latch
        }
    }
}

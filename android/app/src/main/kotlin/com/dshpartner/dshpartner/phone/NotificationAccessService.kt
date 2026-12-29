package com.dshpartner.dshpartner.phone

import android.app.Notification
import android.content.Context
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import android.service.notification.NotificationListenerService
import android.service.notification.StatusBarNotification
import android.util.Log
import com.dshpartner.dshpartner.automation.AutomationEventBridge
import com.dshpartner.dshpartner.logging.NativeFileLogger
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicReference

private const val TAG = "NotificationBridge"

/**
 * 通知监听载体（契约 06 §6.3.3 的载体表：NotificationListenerService / 通知使用权）。
 *
 * ## 为什么判定必须同步问 Dart
 *
 * 「折叠 / 高亮 / 丢弃」是**显示前**的决定。异步问 Dart 就只能事后撤回，
 * 而撤回会闪一下——用户看到通知出现又消失，比不拦更糟。所以这里阻塞等一个
 * 回值，超时（默认 400ms）按「放行」处理：宁可漏拦一条，也不能因为壳侧忙
 * 就把通知卡住不显示。
 *
 * ## 为什么回调里起线程
 *
 * onNotificationPosted 在**主线程**投递，而 Dart 的回包也要回到主线程。
 * 在主线程里等回包是自锁（等的东西排在同一个队列后面）。所以每个回调把
 * 参数抓到后台单线程里再阻塞等，主线程立刻返回。
 *
 * ## 为什么投递必须回主线程
 *
 * FlutterJNI.dispatchPlatformMessage 带 @UiThread 断言，后台线程直调 channel
 * 会抛 RuntimeException；异常从 executor 线程逃逸后由线程默认未捕获处理器
 * 杀掉整个进程。所以投递统一经 main.post 回主线程，后台线程只阻塞等回包。
 *
 * ## 状态不在原生
 *
 * 这里不存规则、不存历史：规则在 Dart（InterceptRuleStore），历史在 Dart
 * （PhoneNotificationHub）。原生只做「取到 → 问 → 转达」，与 08 §8.1 的
 * 分工同形。两份状态一旦存在，「规则看着在、实际不生效」就只是时间问题。
 */
class NotificationAccessService : NotificationListenerService() {

    override fun onCreate() {
        super.onCreate()
        instance = this
    }

    override fun onDestroy() {
        if (instance === this) instance = null
        super.onDestroy()
    }

    override fun onListenerConnected() {
        super.onListenerConnected()
        connected = true
        everConnected = true
        NativeFileLogger.logNative(this, TAG, "INFO", "listener_connected")
    }

    override fun onListenerDisconnected() {
        connected = false
        NativeFileLogger.logNative(this, TAG, "WARN", "listener_disconnected")
        super.onListenerDisconnected()
    }

    override fun onNotificationPosted(sbn: StatusBarNotification?) {
        if (sbn == null) return
        val args = describe(sbn)
        executor.execute {
            try {
                val verdict = invokeSync(METHOD_FILTER, args)
                val action = verdict?.get("action")?.toString() ?: "allow"
                val ruleId = verdict?.get("ruleId")?.toString()
                if (action == "drop") {
                    // 系统已经把通知显示出来了，drop 只能立刻撤回（契约允许的唯一手段：
                    // cancelNotification 是 API 21+ 的公开方法，没有「拦截显示」的 API）。
                    runCatching { cancelNotification(sbn.key) }
                }
                val report = HashMap<String, Any?>(args)
                report["filteredBy"] = if (action == "allow") null else action
                report["ruleId"] = ruleId
                invokeFireAndForget(METHOD_ON_NOTIFICATION, report)
                AutomationEventBridge.emitNotification(
                    packageName = sbn.packageName,
                    title = args["title"]?.toString(),
                    text = args["text"]?.toString(),
                    timestampMs = sbn.postTime,
                )
            } catch (error: Throwable) {
                Log.w(TAG, "notification bridge failed type=${error.javaClass.simpleName}")
                NativeFileLogger.logNative(
                    this@NotificationAccessService,
                    TAG,
                    "WARN",
                    "bridge_failed type=${error.javaClass.simpleName}",
                )
            }
        }
    }

    override fun onNotificationRemoved(sbn: StatusBarNotification?) {
        if (sbn == null) return
        val key = sbn.key
        executor.execute {
            try {
                invokeFireAndForget(METHOD_ON_REMOVED, mapOf("key" to key))
            } catch (error: Throwable) {
                Log.w(TAG, "notification bridge failed type=${error.javaClass.simpleName}")
                NativeFileLogger.logNative(
                    this@NotificationAccessService,
                    TAG,
                    "WARN",
                    "bridge_failed type=${error.javaClass.simpleName}",
                )
            }
        }
    }

    private fun describe(sbn: StatusBarNotification): Map<String, Any?> {
        val extras = sbn.notification?.extras
        val title = extras?.getCharSequence(Notification.EXTRA_TITLE)?.toString() ?: ""
        val text = pickNotificationText(
            extras?.getCharSequence(Notification.EXTRA_BIG_TEXT)?.toString(),
            extras?.getCharSequence(Notification.EXTRA_TEXT)?.toString(),
            extras?.getCharSequence(Notification.EXTRA_SUB_TEXT)?.toString(),
        )
        return mapOf(
            "key" to sbn.key,
            "notificationId" to sbn.id.toString(),
            "app" to sbn.packageName,
            "title" to title,
            "text" to text,
            "postedAt" to Times.isoFromMillis(sbn.postTime),
        )
    }

    /**
     * 同步问 Dart，超时返回 null（调用方按放行处理）。
     *
     * 每次调用都新建 channel 对象是廉价的（MethodChannel 只是名字 + 编解码器），
     * 而缓存一个会带来「注册顺序变了之后拿到旧 messenger」的风险。
     */
    private fun invokeSync(method: String, args: Map<String, Any?>): Map<String, Any?>? {
        if (PhoneCarrierChannel.messenger == null) return null
        val latch = CountDownLatch(1)
        val holder = AtomicReference<Any?>(null)
        postToDart(method, args, object : MethodChannel.Result {
            override fun success(result: Any?) {
                holder.set(result)
                latch.countDown()
            }

            override fun error(code: String, message: String?, details: Any?) {
                latch.countDown()
            }

            override fun notImplemented() {
                latch.countDown()
            }
        })
        if (!latch.await(FILTER_TIMEOUT_MS, TimeUnit.MILLISECONDS)) return null
        val raw = holder.get()
        if (raw !is Map<*, *>) return null
        @Suppress("UNCHECKED_CAST")
        return raw as? Map<String, Any?>
    }

    private fun invokeFireAndForget(method: String, args: Map<String, Any?>) {
        postToDart(method, args, null)
    }

    /**
     * 所有发往 Dart 的调用都从这里回主线程投递。
     *
     * 后台线程只负责阻塞等回包，真正碰 channel 的一律放到 main.post 里；
     * 投递失败时把异常兜在这里，同步路径经 Result.error 唤醒 latch，
     * 异步路径只记一条日志，两者都不让异常逃出 executor 线程。
     */
    private fun postToDart(method: String, args: Map<String, Any?>, result: MethodChannel.Result?) {
        val messenger = PhoneCarrierChannel.messenger
        if (messenger == null) {
            result?.error("no_messenger", "detached", null)
            return
        }
        main.post {
            try {
                MethodChannel(messenger, PhoneCarrierChannel.CHANNEL).invokeMethod(method, args, result)
            } catch (error: Throwable) {
                Log.w(TAG, "post to dart failed type=${error.javaClass.simpleName}")
                result?.error("bridge_failed", error.javaClass.simpleName, null)
            }
        }
    }

    companion object {
        private const val METHOD_FILTER = "filterNotification"
        private const val METHOD_ON_NOTIFICATION = "onNotification"
        private const val METHOD_ON_REMOVED = "onNotificationRemoved"
        private const val FILTER_TIMEOUT_MS = 400L

        private val main = Handler(Looper.getMainLooper())

        private val executor = Executors.newSingleThreadExecutor { runnable ->
            Thread(runnable, "dsh-notification-bridge").apply { isDaemon = true }
        }

        @Volatile
        private var instance: NotificationAccessService? = null

        @Volatile
        var connected: Boolean = false
            private set

        /**
         * 本进程是否曾经收到过 [onListenerConnected]（系统绑定成功过一次）。
         *
         * 只用来区分「从来没绑上」与「绑过、后来断了」：进程刚起来时 [connected]
         * 必然还是 false，但那不代表用户没开通知使用权——列表里明明有本应用。
         * 这两种情形给人看的说明不一样，判 granted 的结果也不该一样。
         */
        @Volatile
        var everConnected: Boolean = false
            private set

        /**
         * 撤回一条已经显示出来的通知（契约 06 §6.3.4 的 drop 落地手段）。
         *
         * 系统没有「拦截显示」的公开 API，drop 只能是显示后立刻撤回。服务没连上
         * 就没法撤回——这时如实报 `capability_lost`，**不假装撤回了**：
         * 假装成功会让模型以为拦住了，而用户看到的通知还在。
         */
        fun cancel(key: String) {
            // 这里拿不到 Context：instance 为空时本方法就该抛，没有别的东西可传。
            // 所以提示走不带 context 的通用文案（断连细分文案只在能读到系统设置时才有意义，
            // 见 PhoneCapability.hint 与 PhoneCarrierChannel 的 capability 分支）。
            val service = instance ?: throw PhoneFailure.capabilityLost(
                PhoneCapability.NOTIFICATION_ACCESS,
                PhoneCapability.hint(PhoneCapability.NOTIFICATION_ACCESS),
            )
            // cancelNotification 是 void：系统没有「这条还在不在」的返回值，
            // 传一个不存在的 key 就是静默无操作。所以这里只能报「已请求撤回」，
            // 不能假装知道它撤回了。能力没授予会抛 SecurityException，那个能分辨。
            runCatching { service.cancelNotification(key) }.getOrElse { error ->
                if (error is SecurityException) {
                    throw PhoneFailure.capabilityLost(PhoneCapability.NOTIFICATION_ACCESS)
                }
                throw error
            }
        }

        /**
         * 通知使用权是否已授予。
         *
         * 没有运行时权限可查，系统也不提供 API：唯一判据是 Settings.Secure 里
         * 的 enabled_notification_listeners 是否包含本组件。用 NotificationManagerCompat
         * 也是同一个来源，但那要引入 androidx 依赖；这里直接读，判据一致。
         */
        fun isEnabled(context: Context): Boolean {
            val flat = Settings.Secure.getString(
                context.contentResolver,
                "enabled_notification_listeners",
            ) ?: return false
            return notificationListenerEnabledIn(
                flat,
                context.packageName,
                NotificationAccessService::class.java.name,
            )
        }
    }
}

/**
 * 从通知正文的三种候选里挑一个给模型看。
 *
 * 顺序是 BIG_TEXT → TEXT → SUB_TEXT，与直觉相反：长文本优先。聊天类与资讯类
 * 通知的 TEXT 常是「你收到一条消息」这种摘要，真正的内容在 BIG_TEXT 里；反过来
 * 先取 TEXT 会让模型拿到一句没信息量的占位。三处都空才返回空串。
 *
 * 纯函数，便于纯 JVM 单测。
 */
fun pickNotificationText(bigText: String?, text: String?, subText: String?): String =
    listOf(bigText, text, subText).firstOrNull { !it.isNullOrEmpty() } ?: ""

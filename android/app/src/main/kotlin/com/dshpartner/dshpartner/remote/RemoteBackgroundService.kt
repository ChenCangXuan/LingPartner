package com.dshpartner.dshpartner.remote

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import android.os.PowerManager
import android.util.Log
import com.dshpartner.dshpartner.MainActivity
import com.dshpartner.dshpartner.R
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel

/**
 * 纯逻辑状态机：决定远程连接在后台时何时启动/停止保活服务以及何时持有唤醒锁。
 *
 * 独立于 Android Framework，便于 JVM 单测直接验证前后台与连断切换组合。
 */
internal class RemoteBackgroundStateMachine {
    var remoteActive: Boolean = false
        private set
    var visibleHosts: Int = 0
        private set
    var startPending: Boolean = false
        private set
    var serviceRunning: Boolean = false
        private set

    val shouldHoldWakeLock: Boolean
        get() = serviceRunning && remoteActive && visibleHosts == 0

    enum class Action {
        NONE,
        START_SERVICE,
        STOP_SERVICE,
        ENTER_BACKGROUND,
        RELEASE_RESOURCES,
    }

    fun setRemoteActive(active: Boolean): Action {
        if (remoteActive == active) return Action.NONE
        remoteActive = active
        if (active) {
            return maybeStartIfVisible()
        }
        return if (serviceRunning) Action.STOP_SERVICE else Action.NONE
    }

    fun onHostStarted(): Action {
        visibleHosts += 1
        if (visibleHosts != 1) return Action.NONE
        if (serviceRunning) return Action.RELEASE_RESOURCES
        return maybeStartIfVisible()
    }

    fun onHostStopped(): Action {
        if (visibleHosts > 0) visibleHosts -= 1
        if (visibleHosts != 0 || !remoteActive) return Action.NONE
        return if (serviceRunning) Action.ENTER_BACKGROUND else Action.NONE
    }

    fun onStartCommandPromoted(): Action {
        val requested = startPending
        startPending = false
        serviceRunning = true
        if (!requested || !remoteActive) return Action.STOP_SERVICE
        if (visibleHosts == 0) return Action.ENTER_BACKGROUND
        return Action.NONE
    }

    fun onStartFailed() {
        startPending = false
    }

    fun onServiceStopped() {
        serviceRunning = false
        startPending = false
    }

    private fun maybeStartIfVisible(): Action {
        if (visibleHosts == 0 || !remoteActive || startPending || serviceRunning) {
            return Action.NONE
        }
        startPending = true
        return Action.START_SERVICE
    }
}

/**
 * 远程连接后台轻量唤醒保活服务（对齐上游 dsh-go 97de736fb 的 RemoteBackgroundService 语义）。
 *
 * 与 `PartnerHostService` 解耦：当用户关闭悬浮伙伴或仅使用远控工作台时，
 * 只要远程隧道处于活跃状态且应用退至后台，本服务以前台服务与 `PARTIAL_WAKE_LOCK`
 * 避免系统休眠掐断长连接；回到前台或断开连接后立即释放唤醒锁。
 */
internal class RemoteBackgroundService : Service() {
    private var wakeLock: PowerManager.WakeLock? = null

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent == null) {
            stateMachine.onServiceStopped()
            stopSelf(startId)
            return START_NOT_STICKY
        }
        try {
            promoteToForeground(buildNotification())
        } catch (error: RuntimeException) {
            Log.w(TAG, "promote foreground failed type=${error.javaClass.simpleName}")
            stateMachine.onServiceStopped()
            stopSelf(startId)
            return START_NOT_STICKY
        }
        running = this
        when (stateMachine.onStartCommandPromoted()) {
            RemoteBackgroundStateMachine.Action.STOP_SERVICE -> stop()
            RemoteBackgroundStateMachine.Action.ENTER_BACKGROUND -> acquireWakeLock()
            else -> Unit
        }
        return START_NOT_STICKY
    }

    private fun promoteToForeground(notification: Notification) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            startForeground(
                NOTIFICATION_ID,
                notification,
                ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE,
            )
            return
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            startForeground(
                NOTIFICATION_ID,
                notification,
                ServiceInfo.FOREGROUND_SERVICE_TYPE_NONE,
            )
            return
        }
        startForeground(NOTIFICATION_ID, notification)
    }

    private fun acquireWakeLock() {
        if (!stateMachine.shouldHoldWakeLock) return
        if (wakeLock?.isHeld == true) return
        try {
            val power = getSystemService(Context.POWER_SERVICE) as PowerManager
            wakeLock = power.newWakeLock(
                PowerManager.PARTIAL_WAKE_LOCK,
                "$packageName:remote-background",
            ).apply {
                setReferenceCounted(false)
                acquire()
            }
        } catch (error: SecurityException) {
            Log.w(TAG, "acquire wake lock failed type=${error.javaClass.simpleName}")
            stop()
        }
    }

    private fun releaseWakeLock() {
        wakeLock?.let { if (it.isHeld) it.release() }
        wakeLock = null
    }

    private fun stop() {
        releaseWakeLock()
        if (running === this) running = null
        stateMachine.onServiceStopped()
        stopForeground(STOP_FOREGROUND_REMOVE)
        stopSelf()
    }

    override fun onTaskRemoved(rootIntent: Intent?) {
        if (running === this) stop()
        super.onTaskRemoved(rootIntent)
    }

    override fun onDestroy() {
        releaseWakeLock()
        if (running === this) running = null
        stateMachine.onServiceStopped()
        super.onDestroy()
    }

    private fun buildNotification(): Notification {
        val manager = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        val channelTitle = getString(R.string.remote_background_channel)
        manager.createNotificationChannel(
            NotificationChannel(CHANNEL_ID, channelTitle, NotificationManager.IMPORTANCE_LOW).apply {
                setShowBadge(false)
            },
        )
        val open = PendingIntent.getActivity(
            this,
            NOTIFICATION_ID,
            Intent(this, MainActivity::class.java)
                .addFlags(Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP),
            PendingIntent.FLAG_IMMUTABLE,
        )
        return Notification.Builder(this, CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_stat_dsh)
            .setContentTitle(channelTitle)
            .setContentText(getString(R.string.remote_background_notification))
            .setContentIntent(open)
            .setOngoing(true)
            .build()
    }

    companion object {
        const val CHANNEL_NAME = "com.dshpartner.dshpartner/remote_background"
        private const val TAG = "DshRemoteBackground"
        private const val CHANNEL_ID = "dsh-remote-background"
        private const val NOTIFICATION_ID = 3092

        // Activity 回调、MethodChannel 回调与 Service 回调均在主线程执行。
        private val stateMachine = RemoteBackgroundStateMachine()
        private var running: RemoteBackgroundService? = null

        fun register(messenger: BinaryMessenger, appContext: Context) {
            val channel = MethodChannel(messenger, CHANNEL_NAME)
            channel.setMethodCallHandler { call, result ->
                when (call.method) {
                    "setRemoteActive" -> {
                        val enabled = call.arguments as? Boolean
                        if (enabled == null) {
                            result.error("INVALID_ARGS", "expected boolean", null)
                        } else {
                            setRemoteActive(appContext, enabled)
                            result.success(null)
                        }
                    }
                    else -> result.notImplemented()
                }
            }
        }

        fun setRemoteActive(context: Context, active: Boolean) {
            applyAction(context, stateMachine.setRemoteActive(active))
        }

        fun onHostStarted(context: Context) {
            applyAction(context, stateMachine.onHostStarted())
        }

        fun onHostStopped() {
            when (stateMachine.onHostStopped()) {
                RemoteBackgroundStateMachine.Action.ENTER_BACKGROUND -> running?.acquireWakeLock()
                else -> Unit
            }
        }

        private fun applyAction(context: Context, action: RemoteBackgroundStateMachine.Action) {
            when (action) {
                RemoteBackgroundStateMachine.Action.START_SERVICE -> startForegroundServiceSafe(context)
                RemoteBackgroundStateMachine.Action.STOP_SERVICE -> running?.stop()
                RemoteBackgroundStateMachine.Action.RELEASE_RESOURCES -> running?.releaseWakeLock()
                RemoteBackgroundStateMachine.Action.ENTER_BACKGROUND -> running?.acquireWakeLock()
                RemoteBackgroundStateMachine.Action.NONE -> Unit
            }
        }

        private fun startForegroundServiceSafe(context: Context) {
            try {
                val started = context.startForegroundService(
                    Intent(context, RemoteBackgroundService::class.java),
                ) != null
                if (!started) stateMachine.onStartFailed()
            } catch (error: RuntimeException) {
                stateMachine.onStartFailed()
                Log.w(TAG, "start foreground service failed type=${error.javaClass.simpleName}")
            }
        }
    }
}

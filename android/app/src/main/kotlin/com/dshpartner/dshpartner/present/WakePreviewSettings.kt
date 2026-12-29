package com.dshpartner.dshpartner.present

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.admin.DevicePolicyManager
import android.content.Context
import android.provider.Settings

/** 一个设备级、跨伙伴的可撤销选择。只存枚举，不复制任务、聊天、日志或身份。 */
internal object WakePreviewSettings {
    private const val FILE = "partner_wake_preferences"
    private const val KEY = "preview"
    fun prefs(context: Context) = context.getSharedPreferences(FILE, Context.MODE_PRIVATE)
    private fun read(context: Context): String? =
        runCatching { prefs(context).getString(KEY, null) }.getOrDefault(WakePreview.HIDE)

    fun details(context: Context): Boolean = WakePreview.details(context.packageName, read(context))

    fun state(context: Context): Map<String, Any> = mapOf(
        "show" to details(context),
        "selected" to (read(context) != null),
        "system" to surface(context).name,
    )

    fun save(context: Context, show: Boolean): Boolean {
        val choice = if (show) WakePreview.SHOW else WakePreview.HIDE
        val old = read(context)
        val p = prefs(context)
        // Android commit 失败仍会更新进程内副本。失败时绝不能把隐藏变成公开。
        if (!p.edit().putString(KEY, choice).commit()) {
            p.edit().putString(KEY, if (show) old ?: WakePreview.HIDE else WakePreview.HIDE).commit()
            return false
        }
        if (!show) hideActiveNotifications(context)
        return true
    }

    private fun hideActiveNotifications(context: Context) {
        val manager = context.getSystemService(NotificationManager::class.java) ?: return
        // 收紧设置时旧通知也必须隐藏；不删除旧提醒，不重放声音、震动或头顶横幅。
        val active = runCatching { manager.activeNotifications }.getOrNull() ?: return
        for (item in active) {
            if (item.notification.channelId != PartnerNotificationCenter.CHANNEL_ID_OUTREACH) continue
            if (item.notification.visibility == Notification.VISIBILITY_SECRET) continue
            runCatching {
                val hidden = Notification.Builder.recoverBuilder(context, item.notification)
                    .setOnlyAlertOnce(true).setVisibility(Notification.VISIBILITY_SECRET).build()
                manager.notify(item.tag, item.id, hidden)
            }.onFailure {
                // 厂商不支持重建时撤下这一份系统镜像，不删除任务或收件箱原记录。
                runCatching { manager.cancel(item.tag, item.id) }
            }
        }
    }

    private fun flag(context: Context, name: String): Boolean? = runCatching {
        when (Settings.Secure.getInt(context.contentResolver, name, -1)) {
            0 -> false
            1 -> true
            else -> null
        }
    }.getOrNull()

    fun surface(context: Context): WakeSurface {
        val nm = context.getSystemService(NotificationManager::class.java) ?: return WakeSurface.HIDDEN
        val id = PartnerNotificationCenter.CHANNEL_ID_OUTREACH
        val channel = runCatching { nm.getNotificationChannel(id) }.getOrElse { return WakeSurface.HIDDEN }
        val visibility = channel?.lockscreenVisibility
        val inherited = NotificationChannel(id, id, NotificationManager.IMPORTANCE_DEFAULT).lockscreenVisibility
        val policy = runCatching {
            context.getSystemService(DevicePolicyManager::class.java)?.getKeyguardDisabledFeatures(null)
        }.getOrNull()
        val enabled = runCatching { nm.areNotificationsEnabled() }.getOrNull()
        val blocked = enabled == false || channel?.importance == NotificationManager.IMPORTANCE_NONE ||
            visibility == Notification.VISIBILITY_SECRET ||
            ((policy ?: 0) and DevicePolicyManager.KEYGUARD_DISABLE_SECURE_NOTIFICATIONS) != 0
        val canRead = enabled == true && policy != null &&
            (visibility == null || visibility == inherited || visibility == Notification.VISIBILITY_PUBLIC) &&
            (policy and DevicePolicyManager.KEYGUARD_DISABLE_UNREDACTED_NOTIFICATIONS) == 0
        return WakePreview.surface(
            allowed = flag(context, "lock_screen_show_notifications"),
            unredacted = canRead && flag(context, "lock_screen_allow_private_notifications") == true,
            blocked = blocked,
        )
    }
}

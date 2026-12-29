package com.dshpartner.dshpartner.present

import android.app.role.RoleManager
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.os.Build
import android.os.Bundle
import android.os.UserManager
import android.provider.Settings
import android.service.voice.VoiceInteractionService
import android.service.voice.VoiceInteractionSession
import android.service.voice.VoiceInteractionSessionService
import android.widget.Toast
import com.dshpartner.dshpartner.MainActivity
import com.dshpartner.dshpartner.PartnerQuickChatActivity

/** 助理只接受系统唤起。按键不会读取前台应用，也不自行打开麦克风。 */
class QuickChatAssistant : VoiceInteractionService() {
    override fun onReady() {
        super.onReady()
        setDisabledShowContext(
            VoiceInteractionSession.SHOW_WITH_ASSIST or VoiceInteractionSession.SHOW_WITH_SCREENSHOT,
        )
    }

    override fun onLaunchVoiceAssistFromKeyguard() {
        QuickChatLauncher.open(this, fromKeyguard = true)
    }
}

class QuickChatSessionService : VoiceInteractionSessionService() {
    override fun onNewSession(args: Bundle?): VoiceInteractionSession =
        object : VoiceInteractionSession(this) {
            override fun onPrepareShow(args: Bundle?, showFlags: Int) {
                super.onPrepareShow(args, showFlags)
                setUiEnabled(false)
            }

            override fun onShow(args: Bundle?, showFlags: Int) {
                super.onShow(args, showFlags)
                // 电源长按也是系统助理手势。让普通 Activity 拥有窗口，解锁时系统可以独立收起助理会话。
                try {
                    QuickChatLauncher.open(this@QuickChatSessionService, fromKeyguard = false)
                } finally {
                    hide()
                }
            }
        }
}

internal object QuickChatLauncher {
    const val ASSIST = "quick_chat_from_assistant"
    const val ALLOW_LOCKED = "lock_partner_conversation_v1"

    fun available(context: Context): Boolean =
        Build.VERSION.SDK_INT >= Build.VERSION_CODES.S &&
            context.getSystemService(RoleManager::class.java)?.isRoleAvailable(RoleManager.ROLE_ASSISTANT) == true

    fun selected(context: Context): Boolean = available(context) &&
        VoiceInteractionService.isActiveService(context, ComponentName(context, QuickChatAssistant::class.java))

    // AOSP Settings exports this action, but it is not a public SDK constant.
    private const val POWER_MENU = "android.settings.ACTION_POWER_MENU_SETTINGS"

    fun settings(context: Context, command: String) {
        check(QuickChatWake.unlocked(context))
        val (actions, search) = when (command) {
            "openAssistant" -> listOf(
                Settings.ACTION_VOICE_INPUT_SETTINGS,
                Settings.ACTION_MANAGE_DEFAULT_APPS_SETTINGS,
            ) to "在设置里搜索「默认应用」，选择「数字助理应用」"
            "openPower" -> listOf(POWER_MENU) to "在设置里搜索「长按电源键」或「侧键」"
            "openSettings" -> listOf(Settings.ACTION_ACCESSIBILITY_SETTINGS) to
                "在设置里搜索「无障碍」，打开「快聊按键」"
            else -> error("unknown quick chat setting")
        }
        for (action in actions + Settings.ACTION_SETTINGS) {
            try {
                context.startActivity(Intent(action).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
            } catch (_: android.content.ActivityNotFoundException) {
                continue
            } catch (_: SecurityException) {
                // 厂商可能只允许系统应用打开手势详情。
                continue
            }
            if (action == Settings.ACTION_SETTINGS) {
                Toast.makeText(context, search, Toast.LENGTH_LONG).show()
            }
            return
        }
        Toast.makeText(context, search, Toast.LENGTH_LONG).show()
    }

    fun open(context: Context, fromKeyguard: Boolean) {
        try {
            if (!selected(context) || context.getSystemService(UserManager::class.java)?.isUserUnlocked != true) return
            if (!fromKeyguard && QuickChatWake.unlocked(context)) {
                if (PartnerQuickChatActivity.isActive) {
                    PartnerQuickChatActivity.launch(context)
                } else if (MainActivity.isForeground && PresentBridge.shared != null) {
                    PresentBridge.shared?.notifyOpenQuickChat(external = false)
                } else {
                    PartnerQuickChatActivity.launch(context)
                }
                return
            }
            if (allowLocked(context)) {
                PartnerQuickChatActivity.launch(context, overLock = true)
                return
            }
            context.startActivity(
                Intent(context, QuickChatUnlockActivity::class.java)
                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_NO_ANIMATION)
                    .putExtra(ASSIST, true),
            )
        } catch (_: RuntimeException) {
            Toast.makeText(context, "快聊暂时无法打开，请在解锁后重试", Toast.LENGTH_SHORT).show()
        }
    }

    fun allowLocked(context: Context): Boolean =
        context.getSharedPreferences("quick_chat_wake", Context.MODE_PRIVATE)
            .getBoolean(ALLOW_LOCKED, false)
}

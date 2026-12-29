package com.dshpartner.dshpartner.sleep

import android.app.role.RoleManager
import android.content.Context
import android.content.Intent
import android.os.Build

/**
 * 系统来电筛选角色的真实读数与申请入口。
 *
 * Android 10 起由系统角色决定谁能筛选中通来电。没有角色时本应用的筛选服务
 * 不会被绑定，界面必须明确显示系统还没交给本应用，不能把计划已保存当成已生效。
 */
internal object NightScreeningRole {
    fun status(context: Context): Map<String, Any?> {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) {
            return linkedMapOf(
                "available" to false,
                "held" to null,
                "reason" to "当前系统没有独立的来电筛选角色。",
            )
        }
        val manager = context.getSystemService(RoleManager::class.java)
            ?: return linkedMapOf("available" to false, "held" to null)
        val available = try {
            manager.isRoleAvailable(RoleManager.ROLE_CALL_SCREENING)
        } catch (_: Throwable) {
            false
        }
        if (!available) return linkedMapOf("available" to false, "held" to false)
        val held = try {
            manager.isRoleHeld(RoleManager.ROLE_CALL_SCREENING)
        } catch (_: Throwable) {
            null
        }
        return linkedMapOf("available" to true, "held" to held)
    }

    /** 回 true 只表示已发起系统角色页面，是否交给本应用以再次读取为准。 */
    fun request(context: Context): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) return false
        val manager = context.getSystemService(RoleManager::class.java) ?: return false
        return try {
            if (manager.isRoleHeld(RoleManager.ROLE_CALL_SCREENING)) return true
            val intent = manager.createRequestRoleIntent(RoleManager.ROLE_CALL_SCREENING)
            intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            context.startActivity(intent)
            true
        } catch (_: Throwable) {
            false
        }
    }
}

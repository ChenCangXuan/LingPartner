package com.dshpartner.dshpartner

import android.app.Activity
import android.content.Intent
import android.os.Bundle

/**
 * Flutter 在源清单和打包清单中都通过实际 Activity 查找开发启动入口。
 * 仅桌面入口参与换色，通知和悬浮窗始终能直接回到 MainActivity。
 */
class AppIconMono : Activity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        try {
            // 只打开本应用，不转发外部 Intent、附加参数或临时 URI 授权。
            startActivity(
                Intent(this, MainActivity::class.java)
                    .setAction(Intent.ACTION_MAIN)
                    .addCategory(Intent.CATEGORY_LAUNCHER)
                    // 与彩色入口共用主活动的任务。桌面图标换色后，旧入口可能已停用。
                    .addFlags(
                        Intent.FLAG_ACTIVITY_NEW_TASK or
                            Intent.FLAG_ACTIVITY_CLEAR_TOP or
                            Intent.FLAG_ACTIVITY_SINGLE_TOP,
                    ),
            )
        } finally {
            finish()
        }
    }
}

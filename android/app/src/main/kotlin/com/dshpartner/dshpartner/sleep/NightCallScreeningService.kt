package com.dshpartner.dshpartner.sleep

import android.os.Build
import android.telecom.Call
import android.telecom.CallScreeningService

/**
 * 安睡期间的来电筛选载体。
 *
 * 只有存在生效计划时才处理来电：名单内家人保持正常响铃，其他号码只请求静音，
 * 从不拒接、挂断或修改网络。系统没有把筛选角色交给本应用时，本类不会被调用。
 */
class NightCallScreeningService : CallScreeningService() {
    override fun onScreenCall(details: Call.Details) {
        val incoming = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            details.callDirection == Call.Details.DIRECTION_INCOMING
        } else {
            true
        }
        if (!incoming) {
            respondToCall(details, allow())
            return
        }
        val number = details.handle?.schemeSpecificPart
        val decision = try {
            NightSleepRuntime.decision(this, number)
        } catch (_: Throwable) {
            NightCallDecision.allowOutsidePlan
        }
        if (decision.silenceRequested) {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                respondToCall(details, silence())
                return
            }
        } else {
            try {
                NightSleepRuntime.rememberRingingFamilyCall(this, number)
            } catch (_: Throwable) {
            }
        }
        respondToCall(details, allow())
    }

    /** 静音请求保留接听、通话记录与通知，系统仍按普通来电展示。 */
    private fun silence(): CallResponse = CallResponse.Builder()
        .setDisallowCall(false)
        .setRejectCall(false)
        .setSilenceCall(true)
        .setSkipCallLog(false)
        .setSkipNotification(false)
        .build()

    private fun allow(): CallResponse = CallResponse.Builder()
        .setDisallowCall(false)
        .setRejectCall(false)
        .setSkipCallLog(false)
        .setSkipNotification(false)
        .build()
}

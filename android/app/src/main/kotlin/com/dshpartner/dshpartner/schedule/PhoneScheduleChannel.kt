package com.dshpartner.dshpartner.schedule

import android.content.Context
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

object PhoneScheduleChannel {
    const val CHANNEL = "dshpartner/phone_schedule"

    @JvmStatic
    fun register(messenger: BinaryMessenger, context: Context) {
        if (!PhoneSchedulePolicy.isProductionPersonal(context.packageName)) return
        val coordinator = PhoneScheduleCoordinator.get(context)
        try {
            coordinator.reconcile(ReconcileReason.APP_START)
        } catch (_: Exception) {
            Unit
        }
        val channel = MethodChannel(messenger, PhoneScheduleProtocol.CHANNEL)
        channel.setMethodCallHandler(PhoneScheduleCallHandler(coordinator))
    }
}

internal class PhoneScheduleCallHandler(
    private val coordinator: PhoneScheduleCoordinator,
) : MethodChannel.MethodCallHandler {
    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        try {
            when (call.method) {
                PhoneScheduleProtocol.LIST -> respond(result, coordinator.list())
                PhoneScheduleProtocol.SAVE -> respond(result, coordinator.save(call.arguments))
                PhoneScheduleProtocol.REMOVE -> respond(result, coordinator.remove(call.arguments))
                else -> result.notImplemented()
            }
        } catch (_: Exception) {
            result.error(PhoneScheduleError.UNAVAILABLE.wire, null, null)
        }
    }

    private fun <T> respond(
        result: MethodChannel.Result,
        outcome: PhoneScheduleResult<T>,
    ) {
        when (outcome) {
            is PhoneScheduleResult.Success -> result.success(outcome.value)
            is PhoneScheduleResult.Failure ->
                result.error(outcome.error.wire, null, null)
        }
    }
}

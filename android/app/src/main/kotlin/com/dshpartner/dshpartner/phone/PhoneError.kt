package com.dshpartner.dshpartner.phone

/**
 * 载体层的稳定失败码（契约 06 §6.3.1 的三类码 + §6.3.13 的失败码表）。
 *
 * ## 为什么用异常而不是返回值
 *
 * Dart 侧的通道协议是 {ok:true,payload} / {ok:false,code,hint}，Kotlin 侧用
 * 抛出 [PhoneFailure] 表达后者：每个载体方法都有一堆提前返回的分支（权限没了、
 * 目录没选过、ID 解析不出来），用返回值表达会让每个调用点都写一遍「检查 → 转
 * 映射」，而漏写一处就是一个静默的空集合。异常让「成功」只有一条出口。
 *
 * 通道层 [PhoneCarrierChannel] 是唯一的捕获点：它把 [PhoneFailure] 翻成
 * {ok:false,...}，其余异常一律翻成 carrier_error:<Type>（不泄漏堆栈与原文）。
 */
class PhoneFailure(
    val code: String,
    val hint: String? = null,
) : Exception(hint ?: code) {
    companion object {
        /** 能力被撤销：permission_revoked:<capability>。 */
        fun permissionRevoked(capability: String, hint: String? = null): PhoneFailure =
            PhoneFailure("${PERMISSION_REVOKED}:$capability", hint)

        /** 运行期丢失：capability_lost:<capability>。 */
        fun capabilityLost(capability: String, hint: String? = null): PhoneFailure =
            PhoneFailure("${CAPABILITY_LOST}:$capability", hint)

        /** 载体缺席：carrier_missing:<tool>。 */
        fun carrierMissing(tool: String): PhoneFailure =
            PhoneFailure("${CARRIER_MISSING}:$tool")

        fun notFound(detail: String): PhoneFailure = PhoneFailure(NOT_FOUND, detail)

        fun badArgument(detail: String): PhoneFailure = PhoneFailure(BAD_ARGUMENT, detail)

        const val PERMISSION_REVOKED = "permission_revoked"
        const val CAPABILITY_LOST = "capability_lost"
        const val CARRIER_MISSING = "carrier_missing"
        const val NOT_FOUND = "not_found"
        const val BAD_ARGUMENT = "bad_argument"
        const val SCREEN_STALE = "screen_stale"
        const val HANDOFF_REQUIRED = "handoff_required"
        const val TIMEOUT = "timeout"
    }
}

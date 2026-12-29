package com.dshpartner.dshpartner.sleep

/** 来自界面的启动请求。号码只写进应用私有存储，不回传明文。 */
internal data class NightSleepStartRequest(
    val revision: String,
    val entries: List<NightFamilyEntry>,
    val restoreAtMillis: Long,
    val remindMissed: Boolean,
)

internal sealed class NightSleepStartParseResult {
    data class Accepted(
        val request: NightSleepStartRequest,
        val startedAtMillis: Long,
    ) : NightSleepStartParseResult()

    data class Invalid(val problem: String) : NightSleepStartParseResult()
}

/**
 * 校验启动请求，不读设备也不写存储。
 *
 * 号码按完整数字归一化，重复号码或重复联系人标识一律拒绝，避免界面显示
 * 与实际放行范围不一致。一次安排最长 24 小时，过期只按时间自然失效。
 */
internal object NightSleepStartParser {
    private const val MAX_TEXT_LENGTH = 128
    private const val MAX_ENTRIES = 64
    private const val MIN_AHEAD_MILLIS = 60_000L
    const val MAX_AHEAD_MILLIS = 24 * 60 * 60 * 1000L

    fun parse(raw: Any?, nowMillis: Long): NightSleepStartParseResult {
        val map = raw as? Map<*, *> ?: return invalid("没有收到安睡安排。")
        val revision = (map["revision"] as? String)?.trim().orEmpty()
        if (revision.isEmpty() || revision.length > MAX_TEXT_LENGTH) {
            return invalid("安排版本无效，请重新检查后再试。")
        }
        val restore = (map["restoreAtMillis"] as? Number)?.toLong()
            ?: return invalid("缺少恢复时间，请重新选择。")
        if (restore <= nowMillis + MIN_AHEAD_MILLIS) {
            return invalid("恢复时间需要晚于现在，请重新选择。")
        }
        if (restore > nowMillis + MAX_AHEAD_MILLIS) {
            return invalid("一次安睡最长不超过 24 小时，请重新选择恢复时间。")
        }
        val remind = map["remindMissed"] as? Boolean
            ?: return invalid("没有说明今晚是否提醒家人未接。")
        val numbers = map["numbers"] as? List<*>
            ?: return invalid("没有收到允许响铃的家人号码。")
        if (numbers.isEmpty() || numbers.size > MAX_ENTRIES) {
            return invalid("响铃名单数量不正确，请重新核对。")
        }
        val entries = ArrayList<NightFamilyEntry>(numbers.size)
        val ids = HashSet<String>()
        val digits = HashSet<String>()
        for (item in numbers) {
            val entry = item as? Map<*, *>
                ?: return invalid("响铃名单格式不正确，请重新核对。")
            val id = (entry["id"] as? String)?.trim().orEmpty()
            if (id.isEmpty() || id.length > MAX_TEXT_LENGTH || !ids.add(id)) {
                return invalid("响铃名单里有重复或缺失的联系人，请重新核对。")
            }
            val canonical = canonicalNightNumber(entry["number"] as? String)
                ?: return invalid("有号码无法确认，请重新核对名单。")
            val identity = nightNumberIdentity(canonical)
            if (!digits.add(identity)) {
                return invalid("响铃名单里有重复号码，请重新核对。")
            }
            entries.add(NightFamilyEntry(id, identity))
        }
        return NightSleepStartParseResult.Accepted(
            NightSleepStartRequest(revision, entries, restore, remind),
            nowMillis,
        )
    }

    private fun invalid(problem: String) = NightSleepStartParseResult.Invalid(problem)
}

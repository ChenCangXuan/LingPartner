package com.dshpartner.dshpartner.present

import android.content.Context
import java.io.File
import org.json.JSONObject

/** 仅从当前角色的已保存档读取。仅首次内存默认档与 Dart 共用大肥鱼；不按目录顺序猜图。 */
internal data class WakePortrait(val name: String, val pack: String?, val still: String?) {
    companion object {
        private const val ACTIVE = "flutter.partner.active_persona_key"
        private const val PROFILES = "flutter.partner.companion_profiles_json"
        fun prefs(context: Context) = context.getSharedPreferences("FlutterSharedPreferences", Context.MODE_PRIVATE)
        fun observes(key: String?) = key == ACTIVE || key == PROFILES || key == "flutter.partner.activePackId"
        fun from(context: Context, snapshot: PresentSnapshot?): WakePortrait {
            val unavailable = WakePortrait("伙伴", null, null)
            return runCatching {
                val prefs = prefs(context)
                val initial = !prefs.contains(ACTIVE) && !prefs.contains(PROFILES) && snapshot?.personaKey.isNullOrBlank()
                val key = if (initial) "dafeiyu" else prefs.getString(ACTIVE, "")?.trim().orEmpty()
                if (key.isEmpty() && snapshot?.personaKey.isNullOrBlank()) return unavailable
                val profile = runCatching {
                    JSONObject(prefs.getString(PROFILES, "{}").orEmpty()).optJSONObject(key)
                }.getOrNull()?.takeIf { it.optString("personaKey") == key }
                val aligned = snapshot?.takeIf { !it.personaKey.isNullOrBlank() && (key.isEmpty() || it.personaKey == key) }
                val name = profile?.optString("displayName")?.trim()?.takeIf { it.isNotBlank() }
                    ?: aligned?.displayName?.trim()?.takeIf { it.isNotBlank() }
                    ?: if (initial) "大肥鱼" else "伙伴"
                val own = if (initial) "gemini" else profile?.optString("packId")?.trim() ?: aligned?.packId.orEmpty()
                // 与 resolveCompanionPackId 相同，只有初始角色且未选择过衣装才继承旧键。
                val selected = if (key == "dafeiyu" && (own == "dafeiyu-core" || own == "gemini") && (initial || profile?.optBoolean("packChoiceSaved") == false)) {
                    prefs.getString("flutter.partner.activePackId", own)?.trim().orEmpty().ifBlank { own }
                } else own
                val id = if (selected == "dafeiyu-core") "gemini" else selected
                if (!id.matches(Regex("[A-Za-z0-9][A-Za-z0-9_-]{0,63}"))) return WakePortrait(name, null, null)
                val parent = File(context.filesDir, "pets").canonicalFile
                val root = File(parent, id)
                if (root.canonicalFile != root || !File(root, "manifest.json").isFile) return WakePortrait(name, null, null)
                val path = listOf("slots/speaking.webp", "slots/idle.webp", "slots/executing.webp")
                    .map { File(root, it) }.firstOrNull { it.isFile && it.canonicalFile == it }
                WakePortrait(name, id, path?.absolutePath)
            }.getOrDefault(unavailable)
        }
    }
}

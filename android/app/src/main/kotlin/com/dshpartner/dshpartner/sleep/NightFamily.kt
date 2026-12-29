package com.dshpartner.dshpartner.sleep

import android.Manifest
import android.app.NotificationManager
import android.content.Context
import android.content.pm.PackageManager
import android.provider.ContactsContract.CommonDataKinds.Phone

/** The phone resolves selected keys again just before enabling a plan.
 * Flutter gets only local keys, display names and the last four digits. */
internal class NightFamily(private val context: Context) {
    val probes = AndroidSleepPreflightProbes(context)
    fun hasAccess(): Boolean = context.checkSelfPermission(Manifest.permission.READ_CONTACTS) ==
        PackageManager.PERMISSION_GRANTED
    fun unfiltered(): Boolean = context.getSystemService(NotificationManager::class.java)
        ?.currentInterruptionFilter == NotificationManager.INTERRUPTION_FILTER_ALL

    private data class Entry(val name: String, val number: String)
    private fun contacts(): Map<String, Entry> {
        if (!hasAccess() || probes.unlocked() != true) return emptyMap()
        val entries = linkedMapOf<String, Entry>()
        context.contentResolver.query(
            Phone.CONTENT_URI, arrayOf(Phone.DISPLAY_NAME, Phone.NUMBER),
            null, null, Phone.DISPLAY_NAME + " ASC",
        )?.use { rows ->
            while (rows.moveToNext()) {
                val name = rows.getString(0)?.trim().orEmpty()
                val number = canonicalNightNumber(rows.getString(1))?.let(::nightNumberIdentity) ?: continue
                if (name.isEmpty() || number.length !in 4..20) continue
                entries[nightNumberKey(number)] = Entry(name, number)
            }
        }
        return entries
    }

    fun choices(): List<Map<String,String>> = contacts().map { (id, row) ->
        mapOf("id" to id, "name" to row.name, "suffix" to row.number.takeLast(4))
    }

    fun resolve(raw: Any?): Map<String, Any?>? {
        val input = raw as? Map<*, *> ?: return null
        val keys = input["ids"] as? List<*> ?: return null
        val contacts = contacts()
        return mapOf(
            "revision" to input["revision"],
            "restoreAtMillis" to input["restoreAtMillis"],
            "remindMissed" to input["remindMissed"],
            "numbers" to keys.map { key ->
                val number = contacts[key as? String ?: return null]?.number ?: return null
                mapOf("id" to key, "number" to number)
            },
        )
    }
}

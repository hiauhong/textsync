package com.hiauhong.textsync.text

import android.content.SharedPreferences
import org.json.JSONArray
import org.json.JSONObject

internal data class SyncComputer(
    val name: String,
    val host: String,
    val port: Int,
    val serviceId: String? = null,
) {
    val address: String get() = if (':' in host) "[$host]:$port" else "$host:$port"
    val id: String get() = address.lowercase()
    val title: String get() = name.ifEmpty { address }

    companion object {
        fun hostInput(value: String): String = value.trim().removeSurrounding("[", "]").trim()

        fun fromLegacyAddress(address: String): SyncComputer? {
            val host = hostInput(address.substringBeforeLast(':', ""))
            val port = address.substringAfterLast(':', "").toIntOrNull() ?: return null
            if (host.isEmpty() || port !in 1..65535) return null
            return SyncComputer("", host, port)
        }
    }
}

internal data class ComputerPreferences(
    val saved: List<SyncComputer> = emptyList(),
    val selected: SyncComputer? = null,
    val autoSelect: Boolean = true,
) {
    fun writeTo(prefs: SharedPreferences) {
        val data = JSONObject()
            .put("saved", JSONArray(saved.map { it.toJson() }))
            .put("selected", selected?.toJson() ?: JSONObject.NULL)
            .put("autoSelect", autoSelect)
        prefs.edit().putString(KEY, data.toString()).apply()
    }

    companion object {
        private const val KEY = "computers"

        fun load(prefs: SharedPreferences): ComputerPreferences {
            val stored = prefs.getString(KEY, null)
            if (stored != null) {
                try {
                    val data = JSONObject(stored)
                    val entries = data.getJSONArray("saved")
                    return ComputerPreferences(
                        saved = (0 until entries.length()).map { entries.getJSONObject(it).toComputer() },
                        selected = data.optJSONObject("selected")?.toComputer(),
                        autoSelect = data.getBoolean("autoSelect"),
                    )
                } catch (_: org.json.JSONException) {
                    // Fall back to the previous format if the directory cannot be read.
                }
            }
            val legacy = SyncComputer.fromLegacyAddress(prefs.getString("lastServerAddress", "").orEmpty())
            return (if (legacy == null) ComputerPreferences()
                else ComputerPreferences(listOf(legacy), legacy, autoSelect = false))
                .also { it.writeTo(prefs) }
        }

        private fun SyncComputer.toJson() = JSONObject()
            .put("name", name)
            .put("host", host)
            .put("port", port)
            .put("serviceId", serviceId)

        private fun JSONObject.toComputer() = SyncComputer(
            getString("name"), getString("host"), getInt("port"),
            optString("serviceId").ifEmpty { null },
        )
    }
}

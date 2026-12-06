package com.qingya.qingya.monitor

import android.content.Context
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.util.Calendar

/**
 * Multi-process config file under app dataDir (shared by UI and :monitor).
 */
object MonitorConfigStore {
    const val LEVEL_OFF = "off"
    const val LEVEL_SILENT = "silent"
    const val LEVEL_ALERT = "alert"

    fun normalizeLevel(raw: String?, fallback: String = LEVEL_ALERT): String {
        return when (raw?.trim()?.lowercase()) {
            LEVEL_OFF -> LEVEL_OFF
            LEVEL_SILENT -> LEVEL_SILENT
            LEVEL_ALERT -> LEVEL_ALERT
            else -> fallback
        }
    }

    data class Config(
        val serverUrl: String = "",
        val key: String = "",
        val notifyEnabled: Boolean = true,
        val confirmLevel: String = LEVEL_ALERT,
        val workingLevel: String = LEVEL_SILENT,
        val doneLevel: String = LEVEL_ALERT,
        val mutedMachines: Set<String> = emptySet(),
        val mutedAgents: Set<String> = emptySet(),
        val muteInForeground: Boolean = true,
        val dndEnabled: Boolean = false,
        val dndStartMinute: Int = 23 * 60,
        val dndEndMinute: Int = 8 * 60,
        val dndAllowConfirm: Boolean = true,
    ) {
        val configured: Boolean get() = serverUrl.isNotBlank() && key.isNotBlank()
        val notifyRed: Boolean get() = confirmLevel != LEVEL_OFF
        val notifyYellow: Boolean get() = workingLevel != LEVEL_OFF
        val notifyGreen: Boolean get() = doneLevel != LEVEL_OFF

        fun isInQuietHours(cal: Calendar = Calendar.getInstance()): Boolean {
            if (!dndEnabled) return false
            val cur = cal.get(Calendar.HOUR_OF_DAY) * 60 + cal.get(Calendar.MINUTE)
            val start = dndStartMinute.coerceIn(0, 1439)
            val end = dndEndMinute.coerceIn(0, 1439)
            if (start == end) return true
            return if (start < end) {
                cur in start until end
            } else {
                cur >= start || cur < end
            }
        }

        fun resolveLevel(
            payload: NotificationPayload,
            isForeground: Boolean,
            cal: Calendar = Calendar.getInstance(),
        ): String {
            if (!notifyEnabled) return LEVEL_OFF
            if (muteInForeground && isForeground) return LEVEL_OFF
            val st = SessionState.parse(payload.state)
            val base = when (st) {
                SessionState.Confirm -> normalizeLevel(confirmLevel, LEVEL_ALERT)
                SessionState.Working -> normalizeLevel(workingLevel, LEVEL_SILENT)
                SessionState.Done -> normalizeLevel(doneLevel, LEVEL_ALERT)
                SessionState.Idle -> LEVEL_OFF
            }
            if (base == LEVEL_OFF) return LEVEL_OFF

            val machineId = payload.machineId.trim()
            if (machineId.isNotEmpty() && mutedMachines.contains(machineId)) {
                return LEVEL_OFF
            }
            val agent = payload.agent.trim().lowercase()
            if (agent.isNotEmpty() && mutedAgents.contains(agent)) {
                return LEVEL_OFF
            }
            if (isInQuietHours(cal)) {
                return if (st == SessionState.Confirm && dndAllowConfirm) base else LEVEL_OFF
            }
            return base
        }
    }

    private fun file(context: Context): File =
        File(context.applicationInfo.dataDir, "monitor_config.json")

    private fun foregroundFile(context: Context): File =
        File(context.applicationInfo.dataDir, "monitor_foreground.txt")

    fun setAppForeground(context: Context, foreground: Boolean) {
        runCatching {
            val target = foregroundFile(context)
            target.writeText(if (foreground) "1" else "0")
        }
    }

    fun isAppForeground(context: Context): Boolean {
        return runCatching {
            val target = foregroundFile(context)
            target.exists() && target.readText().trim() == "1"
        }.getOrDefault(false)
    }

    fun write(context: Context, config: Config) {
        val machinesArr = JSONArray()
        config.mutedMachines.map { it.trim() }.filter { it.isNotEmpty() }.distinct()
            .forEach { machinesArr.put(it) }
        val agentsArr = JSONArray()
        config.mutedAgents.map { it.trim().lowercase() }.filter { it.isNotEmpty() }.distinct()
            .forEach { agentsArr.put(it) }

        val json = JSONObject()
            .put("server_url", config.serverUrl)
            .put("key", config.key)
            .put("notify_enabled", config.notifyEnabled)
            .put("notify_red", config.notifyRed)
            .put("notify_yellow", config.notifyYellow)
            .put("notify_green", config.notifyGreen)
            .put("confirm_level", normalizeLevel(config.confirmLevel, LEVEL_ALERT))
            .put("working_level", normalizeLevel(config.workingLevel, LEVEL_SILENT))
            .put("done_level", normalizeLevel(config.doneLevel, LEVEL_ALERT))
            .put("muted_machines", machinesArr)
            .put("muted_agents", agentsArr)
            .put("mute_in_foreground", config.muteInForeground)
            .put("dnd_enabled", config.dndEnabled)
            .put("dnd_start_minute", config.dndStartMinute.coerceIn(0, 1439))
            .put("dnd_end_minute", config.dndEndMinute.coerceIn(0, 1439))
            .put("dnd_allow_confirm", config.dndAllowConfirm)

        val target = file(context)
        val tmp = File(target.absolutePath + ".tmp")
        tmp.writeText(json.toString())
        if (!tmp.renameTo(target)) {
            target.writeText(json.toString())
            tmp.delete()
        }
    }

    private fun readLevel(o: JSONObject, levelKey: String, legacyBoolKey: String, defaultOn: String): String {
        if (o.has(levelKey)) {
            return normalizeLevel(o.optString(levelKey), defaultOn)
        }
        val legacy = o.optBoolean(legacyBoolKey, true)
        return if (legacy) defaultOn else LEVEL_OFF
    }

    private fun readStringSet(o: JSONObject, key: String, lowercase: Boolean): Set<String> {
        val arr = o.optJSONArray(key) ?: return emptySet()
        val out = LinkedHashSet<String>()
        for (i in 0 until arr.length()) {
            val raw = arr.optString(i).trim()
            if (raw.isNotEmpty()) {
                out.add(if (lowercase) raw.lowercase() else raw)
            }
        }
        return out
    }

    fun read(context: Context): Config {
        val target = file(context)
        if (!target.exists()) return Config()
        return runCatching {
            val o = JSONObject(target.readText())
            val confirmLevel = readLevel(o, "confirm_level", "notify_red", LEVEL_ALERT)
            val workingLevel = readLevel(o, "working_level", "notify_yellow", LEVEL_SILENT)
            val doneLevel = readLevel(o, "done_level", "notify_green", LEVEL_ALERT)
            val notifyEnabled = if (o.has("notify_enabled")) {
                o.optBoolean("notify_enabled", true)
            } else {
                confirmLevel != LEVEL_OFF || workingLevel != LEVEL_OFF || doneLevel != LEVEL_OFF
            }
            Config(
                serverUrl = o.optString("server_url"),
                key = o.optString("key"),
                notifyEnabled = notifyEnabled,
                confirmLevel = confirmLevel,
                workingLevel = workingLevel,
                doneLevel = doneLevel,
                mutedMachines = readStringSet(o, "muted_machines", lowercase = false),
                mutedAgents = readStringSet(o, "muted_agents", lowercase = true),
                muteInForeground = o.optBoolean("mute_in_foreground", true),
                dndEnabled = o.optBoolean("dnd_enabled", false),
                dndStartMinute = o.optInt("dnd_start_minute", 23 * 60).coerceIn(0, 1439),
                dndEndMinute = o.optInt("dnd_end_minute", 8 * 60).coerceIn(0, 1439),
                dndAllowConfirm = o.optBoolean("dnd_allow_confirm", true),
            )
        }.getOrElse { Config() }
    }
}

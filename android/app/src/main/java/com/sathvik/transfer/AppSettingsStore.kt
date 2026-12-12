package com.sathvik.transfer

import android.content.Context
import android.net.Uri
import org.json.JSONArray
import org.json.JSONObject

enum class SaveDestination(val label: String) {
    DownloadsTransfer("Downloads/Transfer"),
    DownloadsRoot("Downloads"),
    AskEveryTime("Ask every time"),
}

data class AppSettings(
    val saveDestination: SaveDestination = SaveDestination.DownloadsTransfer,
    val preferUsbAoa: Boolean = true,
    val autoClearCompleted: Boolean = false,
    val appLockEnabled: Boolean = false,
    val receivedRetentionDays: Int = 0,
)

object AppSettingsStore {
    private const val PREFS = "transfer_app_settings"
    private const val KEY_SAVE_DEST = "save_destination"
    private const val KEY_PREFER_USB = "prefer_usb_aoa"
    private const val KEY_AUTO_CLEAR = "auto_clear_completed"
    private const val KEY_APP_LOCK = "app_lock_enabled"
    private const val KEY_RECEIVED_RETENTION = "received_retention_days"

    fun load(context: Context): AppSettings {
        val prefs = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        val destName = prefs.getString(KEY_SAVE_DEST, SaveDestination.DownloadsTransfer.name)
        val dest = runCatching { SaveDestination.valueOf(destName ?: "") }
            .getOrDefault(SaveDestination.DownloadsTransfer)
        return AppSettings(
            saveDestination = dest,
            preferUsbAoa = prefs.getBoolean(KEY_PREFER_USB, true),
            autoClearCompleted = prefs.getBoolean(KEY_AUTO_CLEAR, false),
            appLockEnabled = prefs.getBoolean(KEY_APP_LOCK, false),
            receivedRetentionDays = prefs.getInt(KEY_RECEIVED_RETENTION, 0),
        )
    }

    fun save(context: Context, settings: AppSettings) {
        context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            .edit()
            .putString(KEY_SAVE_DEST, settings.saveDestination.name)
            .putBoolean(KEY_PREFER_USB, settings.preferUsbAoa)
            .putBoolean(KEY_AUTO_CLEAR, settings.autoClearCompleted)
            .putBoolean(KEY_APP_LOCK, settings.appLockEnabled)
            .putInt(KEY_RECEIVED_RETENTION, settings.receivedRetentionDays)
            .apply()
    }
}

object ReceivedFromMacStore {
    private const val PREFS = "transfer_from_mac_history"
    private const val KEY_ITEMS = "items"
    private const val MAX_ITEMS = 30

    fun load(context: Context): List<MacOutboxItem> {
        val raw = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE).getString(KEY_ITEMS, null) ?: return emptyList()
        return runCatching {
            val arr = JSONArray(raw)
            (0 until arr.length()).mapNotNull { i ->
                val obj = arr.optJSONObject(i) ?: return@mapNotNull null
                val id = obj.optString("id")
                if (id.isBlank()) return@mapNotNull null
                MacOutboxItem(
                    id = id,
                    type = obj.optString("type", "file"),
                    filename = obj.optString("filename").takeIf { it.isNotBlank() },
                    text = obj.optString("text").takeIf { it.isNotBlank() },
                    bytes = obj.optLong("bytes", 0L),
                    delivered = true,
                )
            }
        }.getOrDefault(emptyList())
    }

    fun recordReceived(context: Context, item: MacOutboxItem, savedUri: String? = null) {
        val prefs = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        val raw = prefs.getString(KEY_ITEMS, null)
        val existingArr = runCatching { JSONArray(raw ?: "[]") }.getOrDefault(JSONArray())
        val newArr = JSONArray()
        newArr.put(JSONObject().apply {
            put("id", item.id)
            put("type", item.type)
            put("filename", item.filename ?: "")
            put("text", item.text ?: "")
            put("bytes", item.bytes)
            put("savedAtMs", System.currentTimeMillis())
            if (!savedUri.isNullOrBlank()) put("uri", savedUri)
        })
        for (i in 0 until existingArr.length()) {
            if (newArr.length() >= MAX_ITEMS) break
            val obj = existingArr.optJSONObject(i) ?: continue
            if (obj.optString("id") == item.id) continue
            newArr.put(obj)
        }
        prefs.edit().putString(KEY_ITEMS, newArr.toString()).apply()
    }

    fun reconcileExpired(context: Context, retentionDays: Int) {
        if (retentionDays <= 0) return
        val prefs = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        val raw = prefs.getString(KEY_ITEMS, null) ?: return
        val cutoff = System.currentTimeMillis() - retentionDays.toLong() * 86_400_000L
        val arr = runCatching { JSONArray(raw) }.getOrNull() ?: return
        val kept = JSONArray()
        for (i in 0 until arr.length()) {
            val obj = arr.optJSONObject(i) ?: continue
            val savedAt = obj.optLong("savedAtMs", 0L)
            if (savedAt in 1 until cutoff) {
                val uriStr = obj.optString("uri")
                if (uriStr.isNotBlank()) {
                    runCatching { context.contentResolver.delete(Uri.parse(uriStr), null, null) }
                }
            } else {
                kept.put(obj)
            }
        }
        prefs.edit().putString(KEY_ITEMS, kept.toString()).apply()
    }

    fun clear(context: Context) {
        context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            .edit()
            .remove(KEY_ITEMS)
            .apply()
    }

    fun clearAndDeleteFiles(context: Context): Int {
        val prefs = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        val raw = prefs.getString(KEY_ITEMS, null)
        var deleted = 0
        if (!raw.isNullOrBlank()) {
            val arr = runCatching { JSONArray(raw) }.getOrNull()
            if (arr != null) {
                for (i in 0 until arr.length()) {
                    val obj = arr.optJSONObject(i) ?: continue
                    val uriStr = obj.optString("uri")
                    if (uriStr.isNotBlank()) {
                        val rows = runCatching {
                            context.contentResolver.delete(Uri.parse(uriStr), null, null)
                        }.getOrDefault(0)
                        if (rows > 0) deleted++
                    }
                }
            }
        }
        clear(context)
        return deleted
    }
}

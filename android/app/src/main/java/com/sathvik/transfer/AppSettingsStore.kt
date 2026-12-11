package com.sathvik.transfer

import android.content.Context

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
)

object AppSettingsStore {
    private const val PREFS = "transfer_app_settings"
    private const val KEY_SAVE_DEST = "save_destination"
    private const val KEY_PREFER_USB = "prefer_usb_aoa"
    private const val KEY_AUTO_CLEAR = "auto_clear_completed"
    private const val KEY_APP_LOCK = "app_lock_enabled"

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
        )
    }

    fun save(context: Context, settings: AppSettings) {
        context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            .edit()
            .putString(KEY_SAVE_DEST, settings.saveDestination.name)
            .putBoolean(KEY_PREFER_USB, settings.preferUsbAoa)
            .putBoolean(KEY_AUTO_CLEAR, settings.autoClearCompleted)
            .putBoolean(KEY_APP_LOCK, settings.appLockEnabled)
            .apply()
    }
}

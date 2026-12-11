package com.sathvik.transfer

import android.app.Activity
import android.content.Context
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.darkColorScheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.SideEffect
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.toArgb
import androidx.compose.ui.platform.LocalView
import androidx.core.view.WindowCompat

enum class ThemeMode {
    System,
    Light,
    Dark,
}

data class ThemeSettings(
    val mode: ThemeMode = ThemeMode.System,
    val amoledBlack: Boolean = false,
)

object ThemeStore {
    private const val PREFS = "transfer_theme_prefs"
    private const val KEY_MODE = "theme_mode"
    private const val KEY_AMOLED = "amoled_black"

    fun load(context: Context): ThemeSettings {
        val prefs = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        val modeName = prefs.getString(KEY_MODE, ThemeMode.System.name) ?: ThemeMode.System.name
        val mode = runCatching { ThemeMode.valueOf(modeName) }.getOrDefault(ThemeMode.System)
        val amoled = prefs.getBoolean(KEY_AMOLED, false)
        return ThemeSettings(mode = mode, amoledBlack = amoled)
    }

    fun save(context: Context, settings: ThemeSettings) {
        context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            .edit()
            .putString(KEY_MODE, settings.mode.name)
            .putBoolean(KEY_AMOLED, settings.amoledBlack)
            .apply()
    }
}

private val StandardDarkColorScheme = darkColorScheme(
    primary = Color(0xFF60A5FA),
    onPrimary = Color(0xFF00204A),
    primaryContainer = Color(0xFF1E3A5F),
    onPrimaryContainer = Color(0xFFDBEAFE),
    secondary = Color(0xFF94A3B8),
    onSecondary = Color(0xFF0F172A),
    secondaryContainer = Color(0xFF1E2430),
    onSecondaryContainer = Color(0xFFE2E8F0),
    background = Color(0xFF111318),
    onBackground = Color(0xFFF1F5F9),
    surface = Color(0xFF111318),
    onSurface = Color(0xFFF1F5F9),
    surfaceVariant = Color(0xFF1A1D24),
    onSurfaceVariant = Color(0xFFA1AAB8),
    surfaceContainerLowest = Color(0xFF0C0E12),
    surfaceContainerLow = Color(0xFF161920),
    surfaceContainer = Color(0xFF1A1D24),
    surfaceContainerHigh = Color(0xFF232730),
    surfaceContainerHighest = Color(0xFF2B303B),
    outline = Color(0xFF333947),
    outlineVariant = Color(0xFF262B36),
    error = Color(0xFFF87171),
    errorContainer = Color(0xFF3F1519),
    onErrorContainer = Color(0xFFFECACA),
)

private val AmoledDarkColorScheme = darkColorScheme(
    primary = Color(0xFF5CA9FF),
    onPrimary = Color(0xFF001C3B),
    primaryContainer = Color(0xFF0A2444),
    onPrimaryContainer = Color(0xFFD6E6FF),
    secondary = Color(0xFF94A3B8),
    onSecondary = Color(0xFF0F172A),
    secondaryContainer = Color(0xFF14171D),
    onSecondaryContainer = Color(0xFFE2E8F0),
    background = Color(0xFF000000),
    onBackground = Color(0xFFF1F5F9),
    surface = Color(0xFF000000),
    onSurface = Color(0xFFF1F5F9),
    surfaceVariant = Color(0xFF0C0C0F),
    onSurfaceVariant = Color(0xFF9CA3AF),
    surfaceContainerLowest = Color(0xFF000000),
    surfaceContainerLow = Color(0xFF08080A),
    surfaceContainer = Color(0xFF0C0C0F),
    surfaceContainerHigh = Color(0xFF15151B),
    surfaceContainerHighest = Color(0xFF1E1E26),
    outline = Color(0xFF26262E),
    outlineVariant = Color(0xFF1C1C22),
    error = Color(0xFFFF6B6B),
    errorContainer = Color(0xFF2D0B0E),
    onErrorContainer = Color(0xFFFFB4AB),
)

private val CleanLightColorScheme = lightColorScheme(
    primary = Color(0xFF0066CC),
    onPrimary = Color(0xFFFFFFFF),
    primaryContainer = Color(0xFFE5F0FF),
    onPrimaryContainer = Color(0xFF002B5B),
    secondary = Color(0xFF475569),
    onSecondary = Color(0xFFFFFFFF),
    secondaryContainer = Color(0xFFF1F5F9),
    onSecondaryContainer = Color(0xFF0F172A),
    background = Color(0xFFF6F8FC),
    onBackground = Color(0xFF0F172A),
    surface = Color(0xFFFFFFFF),
    onSurface = Color(0xFF0F172A),
    surfaceVariant = Color(0xFFF1F5F9),
    onSurfaceVariant = Color(0xFF475569),
    surfaceContainer = Color(0xFFFFFFFF),
    surfaceContainerHigh = Color(0xFFF1F5F9),
    outline = Color(0xFFCBD5E1),
    outlineVariant = Color(0xFFE2E8F0),
    error = Color(0xFFDC2626),
    errorContainer = Color(0xFFFEE2E2),
    onErrorContainer = Color(0xFF7F1D1D),
)

@Composable
fun TransferTheme(
    settings: ThemeSettings,
    content: @Composable () -> Unit,
) {
    val systemDark = isSystemInDarkTheme()
    val useDark = when (settings.mode) {
        ThemeMode.System -> systemDark
        ThemeMode.Light -> false
        ThemeMode.Dark -> true
    }
    val colorScheme = when {
        useDark && settings.amoledBlack -> AmoledDarkColorScheme
        useDark -> StandardDarkColorScheme
        else -> CleanLightColorScheme
    }

    val view = LocalView.current
    if (!view.isInEditMode) {
        SideEffect {
            val window = (view.context as Activity).window
            val barColor = colorScheme.background.toArgb()
            @Suppress("DEPRECATION")
            window.statusBarColor = barColor
            @Suppress("DEPRECATION")
            window.navigationBarColor = barColor
            val insetsController = WindowCompat.getInsetsController(window, view)
            insetsController.isAppearanceLightStatusBars = !useDark
            insetsController.isAppearanceLightNavigationBars = !useDark
        }
    }

    MaterialTheme(
        colorScheme = colorScheme,
        content = content,
    )
}

package io.nativesystems.kast

import android.content.Context
import android.content.res.Configuration
import java.util.Locale

/**
 * The texts this side shows (notifications, what went wrong with the
 * microphone), in the language chosen in the app's settings: the phone's
 * own unless one was chosen there.
 */
object Texts {
    private const val PREFS = "kast_ui"
    private const val LANGUAGE = "language"

    /** Remember the app's language: a code such as "fr", or null for the phone's. */
    fun setLanguage(context: Context, code: String?) {
        context.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit().apply {
            if (code == null) remove(LANGUAGE) else putString(LANGUAGE, code)
        }.apply()
    }

    fun get(context: Context, id: Int, vararg args: Any): String {
        val code = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE).getString(LANGUAGE, null)
        val localized = if (code == null) context else {
            val configuration = Configuration(context.resources.configuration)
            configuration.setLocale(Locale.forLanguageTag(code))
            context.createConfigurationContext(configuration)
        }
        return localized.getString(id, *args)
    }
}

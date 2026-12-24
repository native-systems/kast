package io.nativesystems.kast

import android.app.NotificationManager
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import androidx.work.ExistingWorkPolicy
import androidx.work.OneTimeWorkRequestBuilder
import androidx.work.WorkManager

/** Handles the buttons of the "use this metered network?" notification. */
class MeteredReceiver : BroadcastReceiver() {
    companion object {
        const val ALLOW = "io.nativesystems.kast.METERED_ALLOW"
        const val DENY = "io.nativesystems.kast.METERED_DENY"
    }

    override fun onReceive(context: Context, intent: Intent) {
        val app = context.applicationContext
        app.getSystemService(NotificationManager::class.java).cancel(MainActivity.ASK_ID)
        if (intent.action != ALLOW) return
        MainActivity.engine(app)
        MainActivity.whenReady { it.invokeMethod("meteredAnswer", true) }
        // Fetch what is waiting right away; as a job, so the process is kept
        // running for as long as that takes
        WorkManager.getInstance(app).enqueueUniqueWork(
            "kast_check_once",
            ExistingWorkPolicy.REPLACE,
            OneTimeWorkRequestBuilder<CheckWorker>().build()
        )
    }
}

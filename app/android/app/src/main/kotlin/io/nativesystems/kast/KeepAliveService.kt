package io.nativesystems.kast

import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.IBinder
import android.os.PowerManager
import androidx.core.app.NotificationCompat

/**
 * Keeps the app process alive and the CPU awake so the Veilid node inside the
 * Flutter engine can keep receiving while the app is in the background,
 * including after the app is removed from the recent-apps list.
 */
class KeepAliveService : Service() {
    private var wakeLock: PowerManager.WakeLock? = null

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        // If the system restarted this service in a fresh process, bring the node back up
        MainActivity.engine(this)
        val channel = "kast_service"
        getSystemService(NotificationManager::class.java).createNotificationChannel(
            NotificationChannel(channel, Texts.get(this, R.string.channel_connection), NotificationManager.IMPORTANCE_LOW)
        )
        val open = PendingIntent.getActivity(
            this, 0,
            Intent(this, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP),
            PendingIntent.FLAG_IMMUTABLE
        )
        val notification = NotificationCompat.Builder(this, channel)
            .setSmallIcon(R.drawable.ic_notification)
            .setContentTitle(Texts.get(this, R.string.connected_title))
            .setContentText(Texts.get(this, R.string.connected_text))
            .setContentIntent(open)
            .setOngoing(true)
            .build()
        startForeground(1000, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_REMOTE_MESSAGING)

        if (wakeLock == null) {
            wakeLock = getSystemService(PowerManager::class.java)
                .newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "kast:node")
                .apply { acquire() }
        }
        return START_STICKY
    }

    override fun onDestroy() {
        wakeLock?.release()
        wakeLock = null
        super.onDestroy()
    }
}

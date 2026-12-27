package io.nativesystems.kast

import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.IBinder
import androidx.core.app.NotificationCompat

/**
 * Runs while a call is connected, so that Android lets the call go on, with
 * the microphone, when the app is no longer on the screen.
 */
class CallService : Service() {
    companion object {
        const val NAME = "name"
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val channel = "kast_call"
        getSystemService(NotificationManager::class.java).createNotificationChannel(
            NotificationChannel(channel, Texts.get(this, R.string.channel_calls), NotificationManager.IMPORTANCE_LOW)
        )
        val open = PendingIntent.getActivity(
            this, 0,
            Intent(this, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP),
            PendingIntent.FLAG_IMMUTABLE
        )
        val notification = NotificationCompat.Builder(this, channel)
            .setSmallIcon(R.drawable.ic_notification)
            .setContentTitle(Texts.get(this, R.string.call_with, intent?.getStringExtra(NAME) ?: Texts.get(this, R.string.call_a_contact)))
            .setContentText(Texts.get(this, R.string.call_return))
            .setContentIntent(open)
            .setOngoing(true)
            .setUsesChronometer(true)
            .build()
        try {
            startForeground(1001, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE)
        } catch (e: Exception) {
            // Without it the call still works while the app is on the screen
            stopSelf()
        }
        return START_NOT_STICKY
    }
}

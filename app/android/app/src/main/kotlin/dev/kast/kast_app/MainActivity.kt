package dev.kast.kast_app

import android.Manifest
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import androidx.core.app.NotificationCompat
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    companion object {
        const val MESSAGE_CHANNEL = "kast_messages"
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val manager = getSystemService(NotificationManager::class.java)
        manager.createNotificationChannel(
            NotificationChannel(MESSAGE_CHANNEL, "Messages", NotificationManager.IMPORTANCE_HIGH)
        )

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "kast/native")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    // Keep the process, and so the Veilid node, running in the background
                    "startService" -> {
                        if (Build.VERSION.SDK_INT >= 33 &&
                            checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) !=
                            PackageManager.PERMISSION_GRANTED
                        ) {
                            requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), 1)
                        }
                        startForegroundService(Intent(this, KeepAliveService::class.java))
                        result.success(null)
                    }
                    "stopService" -> {
                        stopService(Intent(this, KeepAliveService::class.java))
                        result.success(null)
                    }
                    "notify" -> {
                        val id = call.argument<Int>("id") ?: 0
                        val open = PendingIntent.getActivity(
                            this, 0,
                            Intent(this, MainActivity::class.java)
                                .addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP),
                            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
                        )
                        manager.notify(
                            id,
                            NotificationCompat.Builder(this, MESSAGE_CHANNEL)
                                .setSmallIcon(android.R.drawable.stat_notify_chat)
                                .setContentTitle(call.argument<String>("title"))
                                .setContentText(call.argument<String>("body"))
                                .setContentIntent(open)
                                .setAutoCancel(true)
                                .build()
                        )
                        result.success(null)
                    }
                    "cancel" -> {
                        manager.cancel(call.argument<Int>("id") ?: 0)
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }
    }
}

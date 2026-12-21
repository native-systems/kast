package dev.kast.kast_app

import android.Manifest
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.os.Handler
import android.os.Looper
import android.os.Build
import android.os.Bundle
import androidx.core.app.NotificationCompat
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.FlutterEngineCache
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.plugin.common.MethodChannel
import java.lang.ref.WeakReference

/**
 * The Flutter engine, and with it the Veilid node, belongs to the process, not
 * to this activity. It is created once and cached, so it keeps running when the
 * activity is destroyed, for example when the app is swiped out of recent apps
 * while [KeepAliveService] holds the process alive.
 */
class MainActivity : FlutterActivity() {
    companion object {
        const val MESSAGE_CHANNEL = "kast_messages"
        private const val ENGINE_ID = "kast"
        private var current = WeakReference<MainActivity>(null)

        fun engine(context: Context): FlutterEngine {
            FlutterEngineCache.getInstance().get(ENGINE_ID)?.let { return it }
            val app = context.applicationContext
            // This constructor also registers the app's plugins
            val engine = FlutterEngine(app)
            setUpChannel(app, engine)
            engine.dartExecutor.executeDartEntrypoint(DartExecutor.DartEntrypoint.createDefault())
            FlutterEngineCache.getInstance().put(ENGINE_ID, engine)
            return engine
        }

        private fun setUpChannel(app: Context, engine: FlutterEngine) {
            val manager = app.getSystemService(NotificationManager::class.java)
            manager.createNotificationChannel(
                NotificationChannel(MESSAGE_CHANNEL, "Messages", NotificationManager.IMPORTANCE_HIGH)
            )
            val channel = MethodChannel(engine.dartExecutor.binaryMessenger, "kast/native")
            // Tell the Dart side whenever the network in use becomes metered
            // (mobile data, or Wi-Fi that Android treats as metered, such as a
            // phone hotspot) or stops being so
            val connectivity = app.getSystemService(ConnectivityManager::class.java)
            val main = Handler(Looper.getMainLooper())
            connectivity.registerDefaultNetworkCallback(
                object : ConnectivityManager.NetworkCallback() {
                    override fun onCapabilitiesChanged(network: Network, caps: NetworkCapabilities) {
                        val metered = !caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_METERED)
                        main.post { channel.invokeMethod("metered", metered) }
                    }
                }
            )
            channel
                .setMethodCallHandler { call, result ->
                    when (call.method) {
                        "isMetered" -> result.success(connectivity.isActiveNetworkMetered)
                        // Keep the process, and so the Veilid node, running in the background
                        "startService" -> {
                            val activity = current.get()
                            if (activity != null && Build.VERSION.SDK_INT >= 33 &&
                                activity.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) !=
                                PackageManager.PERMISSION_GRANTED
                            ) {
                                activity.requestPermissions(
                                    arrayOf(Manifest.permission.POST_NOTIFICATIONS), 1
                                )
                            }
                            app.startForegroundService(Intent(app, KeepAliveService::class.java))
                            result.success(null)
                        }
                        "stopService" -> {
                            app.stopService(Intent(app, KeepAliveService::class.java))
                            result.success(null)
                        }
                        "notify" -> {
                            val open = PendingIntent.getActivity(
                                app, 0,
                                Intent(app, MainActivity::class.java)
                                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP),
                                PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
                            )
                            manager.notify(
                                call.argument<Int>("id") ?: 0,
                                NotificationCompat.Builder(app, MESSAGE_CHANNEL)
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

    override fun onCreate(savedInstanceState: Bundle?) {
        current = WeakReference(this)
        super.onCreate(savedInstanceState)
    }

    override fun provideFlutterEngine(context: Context): FlutterEngine = engine(context)

    override fun shouldDestroyEngineWithHost(): Boolean = false
}

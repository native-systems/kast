package io.nativesystems.kast

import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.ServiceConnection
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import java.util.concurrent.Executors
import org.torproject.jni.TorService

/**
 * The Tor client that comes with the app. It runs inside this process and
 * listens on a port of this phone only; the Dart side sends its connections
 * to relays there when they are to go through Tor.
 */
object Tor {
    private var service: TorService? = null
    private var bound = false
    private val asking = Executors.newSingleThreadExecutor()
    private val main = Handler(Looper.getMainLooper())

    private val connection = object : ServiceConnection {
        override fun onServiceConnected(name: ComponentName, binder: IBinder) {
            service = (binder as TorService.LocalBinder).service
        }

        override fun onServiceDisconnected(name: ComponentName) {
            service = null
        }
    }

    /** Start Tor, if it is not running. [state] says when it can be used. */
    fun start(app: Context) {
        if (bound) return
        // A port of its own choosing, so that it never collides with
        // another Tor on this phone, and nothing but SOCKS
        TorService.getTorrc(app).writeText("SOCKSPort auto\nHTTPTunnelPort 0\nClientOnly 1\n")
        // Bound, not started: the service lives as long as this process
        // wants it, and may be created while the app is in the background
        bound = app.bindService(
            Intent(app, TorService::class.java), connection, Context.BIND_AUTO_CREATE
        )
    }

    fun stop(app: Context) {
        if (!bound) return
        bound = false
        service = null
        app.unbindService(connection)
    }

    /**
     * How far Tor has come in joining its network, 0 to 100, and the port
     * it takes connections on, 0 until there is one. Asked of Tor itself,
     * off the main thread.
     */
    fun state(done: (Map<String, Int>) -> Unit) {
        val tor = service
        asking.execute {
            var progress = 0
            var port = 0
            if (tor != null) {
                try {
                    val phase = tor.getInfo("status/bootstrap-phase") ?: ""
                    progress = Regex("PROGRESS=(\\d+)").find(phase)
                        ?.groupValues?.get(1)?.toIntOrNull() ?: 0
                    // "127.0.0.1:9050", in quotes
                    val listeners = tor.getInfo("net/listeners/socks") ?: ""
                    port = Regex(":(\\d+)\"").find(listeners)
                        ?.groupValues?.get(1)?.toIntOrNull() ?: 0
                } catch (_: Exception) {
                    // Not there yet, or gone
                }
            }
            main.post { done(mapOf("progress" to progress, "port" to port)) }
        }
    }
}

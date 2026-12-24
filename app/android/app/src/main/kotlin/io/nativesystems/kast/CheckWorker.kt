package io.nativesystems.kast

import android.content.Context
import androidx.work.CoroutineWorker
import androidx.work.WorkerParameters
import io.flutter.plugin.common.MethodChannel
import kotlin.coroutines.resume
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull

/**
 * Runs on a schedule while the app is closed: starts the engine if the process
 * was gone, then asks the Dart side to connect, fetch waiting messages, notify
 * and disconnect again.
 */
class CheckWorker(context: Context, params: WorkerParameters) : CoroutineWorker(context, params) {
    override suspend fun doWork(): Result = withContext(Dispatchers.Main) {
        MainActivity.engine(applicationContext)
        withTimeoutOrNull(150_000) {
            suspendCancellableCoroutine<Unit> { done ->
                val finish = { if (done.isActive) done.resume(Unit) }
                MainActivity.whenReady { channel ->
                    channel.invokeMethod("backgroundCheck", null, object : MethodChannel.Result {
                        override fun success(result: Any?) = finish()
                        override fun error(code: String, message: String?, details: Any?) = finish()
                        override fun notImplemented() = finish()
                    })
                }
            }
        }
        Result.success()
    }
}

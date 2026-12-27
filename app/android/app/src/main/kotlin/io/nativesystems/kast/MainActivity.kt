package io.nativesystems.kast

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
import android.provider.MediaStore
import android.view.WindowManager
import androidx.core.app.NotificationCompat
import androidx.work.Constraints
import androidx.work.ExistingPeriodicWorkPolicy
import androidx.work.ExistingWorkPolicy
import androidx.work.NetworkType
import androidx.work.OneTimeWorkRequestBuilder
import androidx.work.PeriodicWorkRequestBuilder
import androidx.work.WorkManager
import java.util.concurrent.TimeUnit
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
        private const val CHECK_WORK = "kast_check"
        private const val NETWORK_CHANNEL = "kast_network"
        const val ASK_ID = 999
        private var current = WeakReference<MainActivity>(null)

        private const val PICK_FILE = 4711

        // A contact's shortcut: opens the conversation, and is how the
        // system's share sheet offers the contact directly
        private const val OPEN_CONVERSATION = "io.nativesystems.kast.OPEN_CONVERSATION"
        private const val EXTRA_CONVERSATION = "conversation"
        private const val SHARE_CATEGORY = "io.nativesystems.kast.category.SHARE"

        // Marks a share that was already handed to the Dart side: Android
        // gives the same intent again when the screen is created again
        private const val EXTRA_TAKEN = "io.nativesystems.kast.taken"

        // What another app may hand over in one go
        private const val SHARE_FILES = 10
        private const val SHARE_BYTES = 8L * 1024 * 1024
        private const val PICTURE_SIDE = 1600

        // A photo may be larger than a file may be: it is scaled down
        // before it is sent
        private const val SHARE_PICTURE_BYTES = 64L * 1024 * 1024

        /** A round picture for a contact's shortcut: theirs, or their initial. */
        private fun shortcutIcon(path: String?, name: String): androidx.core.graphics.drawable.IconCompat {
            val side = 192
            val out = android.graphics.Bitmap.createBitmap(side, side, android.graphics.Bitmap.Config.ARGB_8888)
            val canvas = android.graphics.Canvas(out)
            val paint = android.graphics.Paint(android.graphics.Paint.ANTI_ALIAS_FLAG)
            // A contact sent this file. It is read at about the size of the
            // icon (twice, so that a cut from a wide one stays sharp), and
            // not at all if it claims to be enormous: read whole, such a
            // picture would use up the memory and end the app, at every start
            val photo = path?.let { Pictures.decode(it, side * 2, Pictures.MOST_AVATAR_PIXELS) }
            if (photo != null) {
                val crop = minOf(photo.width, photo.height)
                val from = android.graphics.Rect(
                    (photo.width - crop) / 2, (photo.height - crop) / 2,
                    (photo.width + crop) / 2, (photo.height + crop) / 2,
                )
                val clip = android.graphics.Path()
                clip.addCircle(side / 2f, side / 2f, side / 2f, android.graphics.Path.Direction.CW)
                canvas.clipPath(clip)
                paint.isFilterBitmap = true
                canvas.drawBitmap(photo, from, android.graphics.Rect(0, 0, side, side), paint)
            } else {
                paint.color = 0xFF1976D2.toInt()
                canvas.drawCircle(side / 2f, side / 2f, side / 2f, paint)
                paint.color = 0xFFFFFFFF.toInt()
                paint.textSize = side * 0.46f
                paint.textAlign = android.graphics.Paint.Align.CENTER
                val letter = name.trim().take(1).uppercase()
                canvas.drawText(letter, side / 2f, side / 2f - (paint.ascent() + paint.descent()) / 2, paint)
            }
            return androidx.core.graphics.drawable.IconCompat.createWithBitmap(out)
        }

        // A secret on the clipboard, an invite above all, carries this
        // label: by it the app knows its own copy again
        private const val SECRET_LABEL = "Kast invite"
        private const val SECRET_MILLIS = 60_000L

        // When the secret last copied is to be off the clipboard, on the
        // clock that also runs while the phone sleeps; 0 when none is there
        private var secretDue = 0L
        private var secretTimer: Runnable? = null

        /**
         * Put a secret on the clipboard. It is marked as one, so that
         * Android 13 and later do not show it in the preview that follows a
         * copy, and it is taken off again a minute later: see [clearSecret].
         */
        private fun copySecret(app: Context, text: String): Boolean = try {
            val clipboard = app.getSystemService(android.content.ClipboardManager::class.java)
            val clip = android.content.ClipData.newPlainText(SECRET_LABEL, text)
            val extras = android.os.PersistableBundle()
            extras.putBoolean(android.content.ClipDescription.EXTRA_IS_SENSITIVE, true)
            clip.description.extras = extras
            clipboard.setPrimaryClip(clip)
            secretDue = android.os.SystemClock.elapsedRealtime() + SECRET_MILLIS
            val main = Handler(Looper.getMainLooper())
            secretTimer?.let { main.removeCallbacks(it) }
            val timer = Runnable { clearSecret(app) }
            secretTimer = timer
            main.postDelayed(timer, SECRET_MILLIS)
            true
        } catch (e: Exception) {
            false
        }

        /**
         * Take the secret off the clipboard once its minute is over. Where
         * the clipboard can be seen, it is cleared only if it still holds
         * the secret. Android 10 and later show it to an app only while that
         * app is on the screen: unseen, it is cleared all the same, since it
         * most likely still holds the secret, and clearing is allowed.
         */
        private fun clearSecret(app: Context) {
            if (secretDue == 0L || android.os.SystemClock.elapsedRealtime() < secretDue) return
            secretDue = 0L
            secretTimer = null
            try {
                val clipboard = app.getSystemService(android.content.ClipboardManager::class.java)
                // Null when the clipboard is empty, and when it is not shown
                val held = clipboard.primaryClipDescription
                if (held != null && held.label?.toString() != SECRET_LABEL) return
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                    clipboard.clearPrimaryClip()
                } else {
                    clipboard.setPrimaryClip(android.content.ClipData.newPlainText("", ""))
                }
            } catch (e: Exception) {
                // Nothing more can be done about it
            }
        }

        // The Dart call waiting for the user to choose a file
        private var pendingPick: MethodChannel.Result? = null

        // The Dart call waiting for the user to allow the microphone
        private const val ASK_MICROPHONE = 2
        private var pendingMicrophone: MethodChannel.Result? = null
        private var pickMax = 0L

        // Whether screenshots and the preview in recent apps are blocked;
        // remembered here because the activity can be created again
        private var secure = false

        // The Dart side says when it can take calls; until then they wait here
        private var channel: MethodChannel? = null
        private var ready = false
        private val waiting = mutableListOf<(MethodChannel) -> Unit>()

        /** Run [call] on the main thread once the Dart side is listening. */
        fun whenReady(call: (MethodChannel) -> Unit) {
            val ch = channel
            if (ready && ch != null) call(ch) else waiting.add(call)
        }

        private fun askForNotifications() {
            val activity = current.get() ?: return
            if (Build.VERSION.SDK_INT >= 33 &&
                activity.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) !=
                PackageManager.PERMISSION_GRANTED
            ) {
                activity.requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), 1)
            }
        }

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
            // Making it again only gives it its name in the language in use
            fun messageChannel() = manager.createNotificationChannel(
                NotificationChannel(
                    MESSAGE_CHANNEL, Texts.get(app, R.string.channel_messages),
                    NotificationManager.IMPORTANCE_HIGH
                )
            )
            messageChannel()
            val channel = MethodChannel(engine.dartExecutor.binaryMessenger, "kast/native")
            this.channel = channel
            // Tell the Dart side whenever the network in use becomes metered
            // (mobile data, or Wi-Fi that Android treats as metered, such as a
            // phone hotspot) or stops being so
            val connectivity = app.getSystemService(ConnectivityManager::class.java)
            val main = Handler(Looper.getMainLooper())
            connectivity.registerDefaultNetworkCallback(
                object : ConnectivityManager.NetworkCallback() {
                    override fun onCapabilitiesChanged(network: Network, caps: NetworkCapabilities) {
                        val metered = !caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_METERED)
                        main.post { whenReady { it.invokeMethod("metered", metered) } }
                    }
                }
            )
            channel
                .setMethodCallHandler { call, result ->
                    when (call.method) {
                        "ready" -> {
                            ready = true
                            waiting.toList().also { waiting.clear() }.forEach { it(channel) }
                            result.success(null)
                        }
                        // Whether a screen exists; false when started by the
                        // background check or the service
                        "isVisible" -> result.success(current.get() != null)
                        "isMetered" -> result.success(connectivity.isActiveNetworkMetered)
                        // The Tor client inside the app, for connections to relays
                        "torStart" -> {
                            Tor.start(app)
                            result.success(null)
                        }
                        "torState" -> Tor.state { result.success(it) }
                        "torStop" -> {
                            Tor.stop(app)
                            result.success(null)
                        }
                        // Bytes this app has sent and received since the phone started,
                        // as Android counts them on the wire
                        "trafficBytes" -> {
                            val uid = android.os.Process.myUid()
                            val rx = android.net.TrafficStats.getUidRxBytes(uid)
                            val tx = android.net.TrafficStats.getUidTxBytes(uid)
                            result.success(if (rx < 0 || tx < 0) null else rx + tx)
                        }
                                                // The same, received and sent apart
                        "trafficSplit" -> {
                            val uid = android.os.Process.myUid()
                            val rx = android.net.TrafficStats.getUidRxBytes(uid)
                            val tx = android.net.TrafficStats.getUidTxBytes(uid)
                            result.success(if (rx < 0 || tx < 0) null else listOf(rx, tx))
                        }
                        // Encrypt or decrypt the saved profile with a key
                        // that never leaves this device
                        "sealProfile" -> try {
                            result.success(ProfileVault.seal(call.argument<ByteArray>("data")!!))
                        } catch (e: Exception) {
                            result.error("seal", e.toString(), null)
                        }
                        "openProfile" -> try {
                            result.success(ProfileVault.open(call.argument<ByteArray>("data")!!))
                        } catch (e: Exception) {
                            result.error("open", e.toString(), null)
                        }
                        // The language chosen in the settings, for the texts of this side
                        "setLanguage" -> {
                            Texts.setLanguage(app, call.argument<String>("code"))
                            messageChannel()
                            result.success(null)
                        }
                        "setSecure" -> {
                            secure = call.argument<Boolean>("on") ?: false
                            current.get()?.applySecure()
                            result.success(null)
                        }
                        // Copy a picture into the phone's gallery, under Pictures/Kast
                        // Let the user choose any file; a copy of it is handed
                        // to the Dart side
                        "pickFile" -> {
                            val activity = current.get()
                            if (activity == null || pendingPick != null) {
                                result.success(null)
                            } else {
                                pendingPick = result
                                pickMax = (call.argument<Number>("max") ?: 0).toLong()
                                try {
                                    activity.startActivityForResult(
                                        Intent(Intent.ACTION_OPEN_DOCUMENT)
                                            .addCategory(Intent.CATEGORY_OPENABLE)
                                            .setType("*/*"),
                                        PICK_FILE,
                                    )
                                } catch (e: Exception) {
                                    pendingPick = null
                                    result.success(null)
                                }
                            }
                        }
                        // Copy a received file into Downloads/Kast
                        "saveFile" -> {
                            val path = call.argument<String>("path")
                            // A contact chose the name: it is not to say
                            // where the file goes, nor to hide what it is
                            val name = Names.safe(call.argument<String>("name"))
                            if (path == null || Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) {
                                result.success(false)
                            } else {
                                val resolver = app.contentResolver
                                Thread {
                                    val ok = try {
                                        val ext = name.substringAfterLast('.', "").lowercase()
                                        val mime = android.webkit.MimeTypeMap.getSingleton()
                                            .getMimeTypeFromExtension(ext) ?: "application/octet-stream"
                                        val values = android.content.ContentValues()
                                        values.put(MediaStore.MediaColumns.DISPLAY_NAME, name)
                                        values.put(MediaStore.MediaColumns.MIME_TYPE, mime)
                                        values.put(MediaStore.MediaColumns.RELATIVE_PATH, "Download/Kast")
                                        values.put(MediaStore.MediaColumns.IS_PENDING, 1)
                                        val uri = resolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, values)!!
                                        resolver.openOutputStream(uri)!!.use { out ->
                                            java.io.File(path).inputStream().use { it.copyTo(out) }
                                        }
                                        values.clear()
                                        values.put(MediaStore.MediaColumns.IS_PENDING, 0)
                                        resolver.update(uri, values, null, null)
                                        true
                                    } catch (e: Exception) {
                                        false
                                    }
                                    Handler(Looper.getMainLooper()).post { result.success(ok) }
                                }.start()
                            }
                        }
                        // The app's own installation file, to pass to
                        // another phone: where it is, its size, its SHA-256
                        // and that of the certificate it is signed with.
                        // "single" is false for an app installed in several
                        // parts, which one file cannot stand for.
                        "appPackage" -> {
                            Thread {
                                val info: Map<String, Any?>? = try {
                                    val about = app.applicationInfo
                                    val file = java.io.File(about.sourceDir)
                                    val sum = java.security.MessageDigest.getInstance("SHA-256")
                                    file.inputStream().use { input ->
                                        val buf = ByteArray(1 shl 16)
                                        while (true) {
                                            val n = input.read(buf)
                                            if (n < 0) break
                                            sum.update(buf, 0, n)
                                        }
                                    }
                                    val hex = { bytes: ByteArray ->
                                        bytes.joinToString("") { "%02x".format(it) }
                                    }
                                    val signer = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                                        app.packageManager.getPackageInfo(
                                            app.packageName, PackageManager.GET_SIGNING_CERTIFICATES
                                        ).signingInfo?.apkContentsSigners?.firstOrNull()?.let {
                                            hex(
                                                java.security.MessageDigest.getInstance("SHA-256")
                                                    .digest(it.toByteArray())
                                            )
                                        }
                                    } else {
                                        null
                                    }
                                    mapOf(
                                        "path" to file.path,
                                        "size" to file.length(),
                                        "sha256" to hex(sum.digest()),
                                        "signer" to signer,
                                        "single" to about.splitSourceDirs.isNullOrEmpty(),
                                    )
                                } catch (e: Exception) {
                                    null
                                }
                                Handler(Looper.getMainLooper()).post { result.success(info) }
                            }.start()
                        }
                        // Hand a message's text, picture or file to the
                        // system's share sheet. A file is copied under a
                        // name other apps can use, and only that copy is
                        // lent to the app the user picks.
                        "share" -> {
                            val activity = current.get()
                            val text = call.argument<String>("text")
                            val path = call.argument<String>("path")
                            val given = call.argument<String>("name")
                            if (activity == null || (text == null && path == null)) {
                                result.success(false)
                            } else {
                                val dir = java.io.File(app.cacheDir, "shared")
                                Thread {
                                    val send: Intent? = try {
                                        val intent = Intent(Intent.ACTION_SEND)
                                        // What was shared before is no longer needed
                                        dir.deleteRecursively()
                                        if (path == null) {
                                            intent.setType("text/plain")
                                        } else {
                                            val types = android.webkit.MimeTypeMap.getSingleton()
                                            val mime: String
                                            val name: String
                                            if (given != null) {
                                                name = Names.safe(given)
                                                mime = types.getMimeTypeFromExtension(
                                                    name.substringAfterLast('.', "").lowercase()
                                                ) ?: "application/octet-stream"
                                            } else {
                                                val bounds = android.graphics.BitmapFactory.Options()
                                                bounds.inJustDecodeBounds = true
                                                android.graphics.BitmapFactory.decodeFile(path, bounds)
                                                mime = bounds.outMimeType ?: "image/jpeg"
                                                name = "kast-${System.currentTimeMillis()}." +
                                                    (types.getExtensionFromMimeType(mime) ?: "jpg")
                                            }
                                            dir.mkdirs()
                                            val copy = java.io.File(dir, name)
                                            java.io.File(path).copyTo(copy, overwrite = true)
                                            val uri = androidx.core.content.FileProvider.getUriForFile(
                                                app, app.packageName + ".shared", copy
                                            )
                                            intent.setType(mime)
                                            intent.putExtra(Intent.EXTRA_STREAM, uri)
                                            intent.clipData = android.content.ClipData.newRawUri(name, uri)
                                            intent.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                                        }
                                        if (text != null) intent.putExtra(Intent.EXTRA_TEXT, text)
                                        intent
                                    } catch (e: Exception) {
                                        null
                                    }
                                    Handler(Looper.getMainLooper()).post {
                                        val ok = send != null && try {
                                            activity.startActivity(Intent.createChooser(send, null))
                                            true
                                        } catch (e: Exception) {
                                            false
                                        }
                                        result.success(ok)
                                    }
                                }.start()
                            }
                        }
                        // Copy something that is a secret for now, such as
                        // an invite nobody has used yet
                        "copySecret" -> {
                            val text = call.argument<String>("text")
                            result.success(text != null && copySecret(app, text))
                        }
                        // Open a web address from a message in the browser
                        "openUrl" -> {
                            val activity = current.get()
                            val uri = call.argument<String>("url")?.let { android.net.Uri.parse(it) }
                            val web = uri?.scheme?.lowercase().let { it == "http" || it == "https" }
                            result.success(
                                activity != null && uri != null && web && try {
                                    activity.startActivity(
                                        Intent(Intent.ACTION_VIEW, uri).addCategory(Intent.CATEGORY_BROWSABLE)
                                    )
                                    true
                                } catch (e: Exception) {
                                    false
                                }
                            )
                        }
                        // The contacts to offer in the system's share sheet,
                        // most recent first; an empty list offers none
                        "shareTargets" -> {
                            val targets = call.arguments as? List<*> ?: emptyList<Any>()
                            Thread {
                                try {
                                    val shortcuts = targets.filterIsInstance<Map<*, *>>().take(5).mapIndexedNotNull { rank, t ->
                                        val id = t["id"] as? String ?: return@mapIndexedNotNull null
                                        val name = (t["name"] as? String)?.ifBlank { null } ?: return@mapIndexedNotNull null
                                        androidx.core.content.pm.ShortcutInfoCompat.Builder(app, id)
                                            .setShortLabel(name)
                                            .setLongLived(true)
                                            .setRank(rank)
                                            .setCategories(setOf(SHARE_CATEGORY))
                                            .setPerson(androidx.core.app.Person.Builder().setName(name).build())
                                            .setIcon(shortcutIcon(t["avatar"] as? String, name))
                                            .setIntent(
                                                Intent(app, MainActivity::class.java)
                                                    .setAction(OPEN_CONVERSATION)
                                                    .putExtra(EXTRA_CONVERSATION, id)
                                            )
                                            .build()
                                    }
                                    androidx.core.content.pm.ShortcutManagerCompat.removeAllDynamicShortcuts(app)
                                    if (shortcuts.isNotEmpty()) {
                                        androidx.core.content.pm.ShortcutManagerCompat.addDynamicShortcuts(app, shortcuts)
                                    }
                                } catch (e: Throwable) {
                                    // The share sheet then offers no
                                    // contacts. Nothing is written to the
                                    // system's log: the app does that only
                                    // while "Write a debug log" is on, and
                                    // only from the Dart side, which knows
                                    // the setting.
                                }
                            }.start()
                            result.success(null)
                        }
                        // A copy of a picture to send in its place: scaled
                        // down, the right way up, and holding nothing of the
                        // file it came from but what it shows. See Pictures.
                        "cleanPicture" -> {
                            val path = call.argument<String>("path")
                            val side = call.argument<Int>("side") ?: PICTURE_SIDE
                            val quality = call.argument<Int>("quality") ?: 80
                            if (path == null) {
                                result.success(null)
                            } else {
                                val dir = java.io.File(app.cacheDir, "clean")
                                Thread {
                                    val made = Pictures.clean(path, dir, side, quality)
                                    Handler(Looper.getMainLooper()).post { result.success(made) }
                                }.start()
                            }
                        }
                        "saveImage" -> {
                            val path = call.argument<String>("path")
                            if (path == null || Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) {
                                result.success(false)
                            } else {
                                val resolver = app.contentResolver
                                Thread {
                                    val ok = try {
                                        val bounds = android.graphics.BitmapFactory.Options()
                                        bounds.inJustDecodeBounds = true
                                        android.graphics.BitmapFactory.decodeFile(path, bounds)
                                        val mime = bounds.outMimeType ?: "image/jpeg"
                                        val ext = android.webkit.MimeTypeMap.getSingleton()
                                            .getExtensionFromMimeType(mime) ?: "jpg"
                                        val values = android.content.ContentValues()
                                        values.put(MediaStore.MediaColumns.DISPLAY_NAME, "kast-${System.currentTimeMillis()}.$ext")
                                        values.put(MediaStore.MediaColumns.MIME_TYPE, mime)
                                        values.put(MediaStore.MediaColumns.RELATIVE_PATH, "Pictures/Kast")
                                        values.put(MediaStore.MediaColumns.IS_PENDING, 1)
                                        val uri = resolver.insert(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, values)!!
                                        resolver.openOutputStream(uri)!!.use { out ->
                                            java.io.File(path).inputStream().use { it.copyTo(out) }
                                        }
                                        values.clear()
                                        values.put(MediaStore.MediaColumns.IS_PENDING, 0)
                                        resolver.update(uri, values, null, null)
                                        true
                                    } catch (e: Exception) {
                                        false
                                    }
                                    Handler(Looper.getMainLooper()).post { result.success(ok) }
                                }.start()
                            }
                        }
                        // Wake up every so often to fetch messages; 0 stops it
                        "scheduleChecks" -> {
                            val minutes = call.argument<Int>("minutes") ?: 0
                            val work = WorkManager.getInstance(app)
                            if (minutes <= 0) {
                                work.cancelUniqueWork(CHECK_WORK)
                            } else {
                                askForNotifications()
                                work.enqueueUniquePeriodicWork(
                                    CHECK_WORK,
                                    ExistingPeriodicWorkPolicy.UPDATE,
                                    PeriodicWorkRequestBuilder<CheckWorker>(
                                        minutes.toLong(), TimeUnit.MINUTES
                                    ).setConstraints(
                                        Constraints.Builder()
                                            .setRequiredNetworkType(NetworkType.CONNECTED)
                                            .build()
                                    ).build()
                                )
                            }
                            result.success(null)
                        }
                        // Keep the process, and so the Veilid node, running in the background
                        // One check after a short delay, to try the feature
                        // without waiting for the schedule
                        "checkSoon" -> {
                            askForNotifications()
                            WorkManager.getInstance(app).enqueueUniqueWork(
                                "kast_check_once",
                                ExistingWorkPolicy.REPLACE,
                                OneTimeWorkRequestBuilder<CheckWorker>()
                                    .setInitialDelay(
                                        (call.argument<Int>("seconds") ?: 30).toLong(),
                                        TimeUnit.SECONDS
                                    ).build()
                            )
                            result.success(null)
                        }
                        // Ask whether to use the metered network just joined
                        "askMetered" -> {
                            manager.createNotificationChannel(
                                NotificationChannel(
                                    NETWORK_CHANNEL, Texts.get(app, R.string.channel_metered),
                                    NotificationManager.IMPORTANCE_DEFAULT
                                )
                            )
                            fun button(action: String, code: Int) = PendingIntent.getBroadcast(
                                app, code,
                                Intent(app, MeteredReceiver::class.java).setAction(action),
                                PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
                            )
                            val open = PendingIntent.getActivity(
                                app, 0,
                                Intent(app, MainActivity::class.java)
                                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP),
                                PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
                            )
                            manager.notify(
                                ASK_ID,
                                NotificationCompat.Builder(app, NETWORK_CHANNEL)
                                    .setSmallIcon(R.drawable.ic_notification)
                                    .setContentTitle(Texts.get(app, R.string.metered_title))
                                    .setContentText(Texts.get(app, R.string.metered_text))
                                    .setContentIntent(open)
                                    .setAutoCancel(true)
                                    .addAction(0, Texts.get(app, R.string.metered_use), button(MeteredReceiver.ALLOW, 1))
                                    .addAction(0, Texts.get(app, R.string.metered_stay), button(MeteredReceiver.DENY, 2))
                                    .build()
                            )
                            result.success(null)
                        }
                        "cancelAsk" -> {
                            manager.cancel(ASK_ID)
                            result.success(null)
                        }
                        "startService" -> {
                            askForNotifications()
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
                                    .setSmallIcon(R.drawable.ic_notification)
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
                        // Voice calls: the microphone, the sound and the ring
                        "microphone" -> {
                            val activity = current.get()
                            val granted = app.checkSelfPermission(Manifest.permission.RECORD_AUDIO) ==
                                PackageManager.PERMISSION_GRANTED
                            if (granted || activity == null || pendingMicrophone != null) {
                                result.success(granted)
                            } else {
                                pendingMicrophone = result
                                activity.requestPermissions(
                                    arrayOf(Manifest.permission.RECORD_AUDIO), ASK_MICROPHONE,
                                )
                            }
                        }
                        // Voice messages
                        "voiceStart" -> result.success(
                            if (CallAudio.active()) Texts.get(app, R.string.voice_not_in_call) else VoiceNote.start(app)
                        )
                        "voiceLevel" -> result.success(VoiceNote.level())
                        "voiceStop" -> result.success(VoiceNote.stop())
                        "voiceCancel" -> {
                            VoiceNote.cancel()
                            result.success(null)
                        }
                        "voicePlay" -> result.success(
                            VoiceNote.play(
                                call.argument<String>("path")!!,
                                call.argument<Int>("from") ?: 0,
                            )
                        )
                        "voicePause" -> result.success(VoiceNote.pause(call.arguments as Boolean))
                        "voiceState" -> result.success(VoiceNote.state())
                        "voiceEnd" -> {
                            VoiceNote.stopPlaying()
                            result.success(null)
                        }
                        "callStart" -> {
                            VoiceNote.stopAll()
                            val problem = CallAudio.start(app, channel)
                            if (problem == null) {
                                try {
                                    app.startForegroundService(
                                        Intent(app, CallService::class.java)
                                            .putExtra(CallService.NAME, call.argument<String>("name"))
                                    )
                                } catch (e: Exception) {
                                    // The call goes on while the app is on the screen
                                }
                            }
                            result.success(problem)
                        }
                        "callStop" -> {
                            CallAudio.silence()
                            CallAudio.stop(app)
                            app.stopService(Intent(app, CallService::class.java))
                            result.success(null)
                        }
                        "callFrame" -> {
                            CallAudio.frame(call.arguments as ByteArray)
                            result.success(null)
                        }
                        "callMute" -> {
                            CallAudio.mute(call.arguments as Boolean)
                            result.success(null)
                        }
                        "callSpeaker" -> {
                            CallAudio.speaker(app, call.arguments as Boolean)
                            result.success(null)
                        }
                        "callStats" -> result.success(CallAudio.stats())
                        "callRing" -> {
                            CallAudio.ring(app, call.arguments as Boolean)
                            result.success(null)
                        }
                        "callSilence" -> {
                            CallAudio.silence()
                            result.success(null)
                        }
                        else -> result.notImplemented()
                    }
                }
        }
    }

    private fun applySecure() {
        if (secure) {
            window.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
        } else {
            window.clearFlags(WindowManager.LayoutParams.FLAG_SECURE)
        }
    }

    @Deprecated("Deprecated in Java")
    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == ASK_MICROPHONE) {
            pendingMicrophone?.success(
                grantResults.firstOrNull() == PackageManager.PERMISSION_GRANTED
            )
            pendingMicrophone = null
        }
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (requestCode != PICK_FILE) {
            super.onActivityResult(requestCode, resultCode, data)
            return
        }
        val result = pendingPick ?: return
        pendingPick = null
        val uri = data?.data
        // The system's picker stands in between, but what comes back is
        // an address like any other: not one of the app's own files
        if (resultCode != RESULT_OK || uri == null || uri.scheme != "content" || isOwn(uri)) {
            result.success(null)
            return
        }
        val max = pickMax
        val resolver = applicationContext.contentResolver
        val dir = java.io.File(cacheDir, "picked")
        Thread {
            val answer: Map<String, Any>? = try {
                var name = "file"
                resolver.query(uri, arrayOf(android.provider.OpenableColumns.DISPLAY_NAME), null, null, null)
                    ?.use { c -> if (c.moveToFirst()) c.getString(0)?.let { name = it } }
                // Whoever serves the file chose its name
                name = Names.safe(name)
                dir.deleteRecursively()
                dir.mkdirs()
                val copy = java.io.File(dir, "upload")
                var total = 0L
                var tooLarge = false
                resolver.openInputStream(uri)!!.use { input ->
                    copy.outputStream().use { out ->
                        val buffer = ByteArray(65536)
                        while (true) {
                            val n = input.read(buffer)
                            if (n < 0) break
                            total += n
                            if (max > 0 && total > max) {
                                tooLarge = true
                                break
                            }
                            out.write(buffer, 0, n)
                        }
                    }
                }
                if (tooLarge) {
                    copy.delete()
                    mapOf("error" to Texts.get(applicationContext, R.string.file_too_large))
                } else {
                    mapOf("path" to copy.path, "name" to name)
                }
            } catch (e: Exception) {
                mapOf("error" to Texts.get(applicationContext, R.string.file_unreadable))
            }
            Handler(Looper.getMainLooper()).post { result.success(answer) }
        }.start()
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        current = WeakReference(this)
        applySecure()
        super.onCreate(savedInstanceState)
        takeShared(intent)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        takeShared(intent)
    }

    /**
     * Something shared to Kast from another app, or a contact's shortcut:
     * tell the Dart side which conversation, what text and which files.
     * Files are copied first, since the other app only lends them for a
     * moment; a picture is scaled down as one picked in the app would be.
     */
    private fun takeShared(intent: Intent?) {
        val action = intent?.action ?: return
        val sharing = action == Intent.ACTION_SEND || action == Intent.ACTION_SEND_MULTIPLE
        if (!sharing && action != OPEN_CONVERSATION) return
        if (intent.getBooleanExtra(EXTRA_TAKEN, false) ||
            intent.flags and Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY != 0
        ) return
        intent.putExtra(EXTRA_TAKEN, true)
        val conversation = intent.getStringExtra(EXTRA_CONVERSATION)
            ?: intent.getStringExtra("android.intent.extra.shortcut.ID")
        if (!sharing) {
            whenReady { it.invokeMethod("shared", mapOf("conv" to conversation)) }
            return
        }
        val text = intent.getCharSequenceExtra(Intent.EXTRA_TEXT)?.toString()
        @Suppress("DEPRECATION")
        val given: List<android.net.Uri> = if (action == Intent.ACTION_SEND) {
            listOfNotNull(intent.getParcelableExtra<android.net.Uri>(Intent.EXTRA_STREAM))
        } else {
            intent.getParcelableArrayListExtra<android.net.Uri>(Intent.EXTRA_STREAM) ?: emptyList()
        }
        // Only what another app's provider lends. A file:// address could
        // name one of Kast's own files, and so could the address of one of
        // Kast's own providers: either would be read with the app's own
        // rights and offered for sending to a contact the other app chose.
        val uris = given.filterIsInstance<android.net.Uri>()
            .filter { it.scheme == "content" && !isOwn(it) }
        val declared = intent.type
        val resolver = applicationContext.contentResolver
        val dir = java.io.File(cacheDir, "incoming/${System.currentTimeMillis()}")
        Thread {
            val files = uris.take(SHARE_FILES).mapIndexed { i, uri -> copyShared(resolver, uri, declared, java.io.File(dir, "$i")) }
            val more = uris.size - files.size
            Handler(Looper.getMainLooper()).post {
                whenReady {
                    it.invokeMethod(
                        "shared",
                        mapOf("conv" to conversation, "text" to text, "files" to files, "more" to more),
                    )
                }
            }
        }.start()
    }

    /**
     * Whether a content address is served by this app itself: by the
     * provider that lends out what the app shares, by the picture picker's,
     * which reaches the whole cache folder, or by any other. An address
     * that cannot be judged counts as the app's own.
     */
    private fun isOwn(uri: android.net.Uri): Boolean {
        return try {
            // Without the user that may stand in front: "0@authority"
            val authority = (uri.authority ?: "").substringAfterLast('@')
            val own = packageName
            if (authority.isEmpty()) return true
            if (authority.equals(own, ignoreCase = true) ||
                authority.startsWith("$own.", ignoreCase = true)
            ) return true
            // And whatever else the system says is a provider of this app
            packageManager.resolveContentProvider(authority, 0)?.packageName == own
        } catch (e: Exception) {
            true
        }
    }

    /** One shared file, copied into [dir]: where it is, or why it is not. */
    private fun copyShared(
        resolver: android.content.ContentResolver,
        uri: android.net.Uri,
        declared: String?,
        dir: java.io.File,
    ): Map<String, Any> {
        var name = "file"
        try {
            resolver.query(uri, arrayOf(android.provider.OpenableColumns.DISPLAY_NAME), null, null, null)
                ?.use { c -> if (c.moveToFirst()) c.getString(0)?.let { name = it } }
        } catch (e: Exception) {
            // A name is not owed
        }
        // The other app chose the name, and a contact is to receive it
        name = Names.safe(name)
        return try {
            dir.mkdirs()
            val mime = resolver.getType(uri) ?: declared ?: ""
            val still = mime.startsWith("image/") && mime != "image/gif" && mime != "image/svg+xml"
            val copy = java.io.File(dir, "file")
            val most = if (still) SHARE_PICTURE_BYTES else SHARE_BYTES
            var total = 0L
            var tooLarge = false
            resolver.openInputStream(uri)!!.use { input ->
                copy.outputStream().use { out ->
                    val buffer = ByteArray(65536)
                    while (true) {
                        val n = input.read(buffer)
                        if (n < 0) break
                        total += n
                        if (total > most) {
                            tooLarge = true
                            break
                        }
                        out.write(buffer, 0, n)
                    }
                }
            }
            if (still && !tooLarge) {
                // Sent as a picture: not the file itself, which may say
                // where and with what it was taken, but its pixels in a
                // new one
                val picture = Pictures.clean(copy.path, dir, PICTURE_SIDE, 80)
                if (picture != null) {
                    copy.delete()
                    return mapOf("path" to picture, "name" to name, "picture" to true)
                }
                // Not a picture after all: sent as the file it is
                if (total > SHARE_BYTES) tooLarge = true
            }
            if (tooLarge) {
                copy.delete()
                mapOf("name" to name, "error" to "too large: 8 MB at most")
            } else {
                mapOf("path" to copy.path, "name" to name, "picture" to false)
            }
        } catch (e: Exception) {
            // The Dart side is told, and shows it; the system's log is not
            mapOf("name" to name, "error" to "could not be read")
        }
    }

    // A recording does not go on once the app has left the screen
    override fun onStop() {
        VoiceNote.cancel()
        super.onStop()
    }

    override fun onDestroy() {
        if (current.get() === this) current.clear()
        super.onDestroy()
    }

    override fun provideFlutterEngine(context: Context): FlutterEngine = engine(context)

    override fun shouldDestroyEngineWithHost(): Boolean = false
}

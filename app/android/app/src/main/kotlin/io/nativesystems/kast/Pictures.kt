package io.nativesystems.kast

import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.ImageDecoder
import android.graphics.Matrix
import android.graphics.Rect
import android.media.ExifInterface
import android.os.Build
import java.io.File

/**
 * Pictures as their pixels and nothing else.
 *
 * A photo's file carries more than the photo: where and when it was taken,
 * with which phone, comments, sometimes a small copy of the picture as it
 * was before it was cropped. None of that is to reach a contact. So a
 * picture that the app sends is never the file it was given: the file is
 * decoded, the pixels are drawn onto an empty bitmap, and a new file is
 * encoded from that. No byte of the original is copied.
 */
object Pictures {
    /** More than a phone's camera makes: a larger picture is refused unread */
    const val MOST_PIXELS = 300L * 1000 * 1000

    /** For a picture a contact sent as theirs; the app makes them far smaller */
    const val MOST_AVATAR_PIXELS = 4096L * 4096

    /**
     * The picture in the file at [path], the right way up and at most
     * [side] pixels along its longer edge. Null when the file is not a
     * picture, holds more than [mostPixels] pixels, or does not fit in
     * memory: nothing is thrown, an error for want of memory included.
     */
    fun decode(path: String, side: Int, mostPixels: Long): Bitmap? {
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                // This decoder turns the picture the way the file says it
                // was taken, and reads it at the size asked for
                return ImageDecoder.decodeBitmap(
                    ImageDecoder.createSource(File(path))
                ) { decoder, info, _ ->
                    val w = info.size.width
                    val h = info.size.height
                    if (w.toLong() * h > mostPixels) {
                        throw IllegalArgumentException("too large")
                    }
                    // Not in the graphics memory: it is drawn from below
                    decoder.allocator = ImageDecoder.ALLOCATOR_SOFTWARE
                    val longest = maxOf(w, h)
                    if (longest > side) {
                        decoder.setTargetSize(
                            maxOf(1, (w.toLong() * side / longest).toInt()),
                            maxOf(1, (h.toLong() * side / longest).toInt()),
                        )
                    }
                }
            }
            // Before Android 9: the size first, without reading the picture
            val bounds = BitmapFactory.Options()
            bounds.inJustDecodeBounds = true
            BitmapFactory.decodeFile(path, bounds)
            val w = bounds.outWidth
            val h = bounds.outHeight
            if (w <= 0 || h <= 0 || w.toLong() * h > mostPixels) return null
            // Halved while it is read, down to less than twice the size
            // wanted, so that a large photo never sits in memory whole
            val longest = maxOf(w, h)
            var sample = 1
            while (longest / (sample * 2) >= side) sample *= 2
            val options = BitmapFactory.Options()
            options.inSampleSize = sample
            val read = BitmapFactory.decodeFile(path, options) ?: return null
            // This decoder leaves the picture as the camera's sensor saw it
            val turn = Matrix()
            when (orientation(path)) {
                ExifInterface.ORIENTATION_FLIP_HORIZONTAL -> turn.setScale(-1f, 1f)
                ExifInterface.ORIENTATION_ROTATE_180 -> turn.setRotate(180f)
                ExifInterface.ORIENTATION_FLIP_VERTICAL -> {
                    turn.setRotate(180f)
                    turn.postScale(-1f, 1f)
                }
                ExifInterface.ORIENTATION_TRANSPOSE -> {
                    turn.setRotate(90f)
                    turn.postScale(-1f, 1f)
                }
                ExifInterface.ORIENTATION_ROTATE_90 -> turn.setRotate(90f)
                ExifInterface.ORIENTATION_TRANSVERSE -> {
                    turn.setRotate(-90f)
                    turn.postScale(-1f, 1f)
                }
                ExifInterface.ORIENTATION_ROTATE_270 -> turn.setRotate(-90f)
            }
            val scale = side.toFloat() / maxOf(read.width, read.height)
            if (scale < 1f) turn.postScale(scale, scale)
            val turned = Bitmap.createBitmap(read, 0, 0, read.width, read.height, turn, true)
            if (turned !== read) read.recycle()
            return turned
        } catch (e: Throwable) {
            return null
        }
    }

    /** How the file says its picture is to be turned before it is shown */
    private fun orientation(path: String): Int = try {
        ExifInterface(path).getAttributeInt(
            ExifInterface.TAG_ORIENTATION,
            ExifInterface.ORIENTATION_NORMAL,
        )
    } catch (e: Throwable) {
        ExifInterface.ORIENTATION_NORMAL
    }

    /**
     * Encode [picture] into a new file in [dir]: a JPEG, or a PNG when the
     * picture is transparent in places. The pixels are first drawn onto an
     * empty bitmap, so that whatever the decoder attached to the one it
     * made (the camera's colour profile, a map of extra brightness) stays
     * behind. Null if that fails.
     */
    fun write(picture: Bitmap, dir: File, quality: Int): File? {
        try {
            val clear = picture.hasAlpha()
            val fresh = Bitmap.createBitmap(
                picture.width, picture.height, Bitmap.Config.ARGB_8888
            )
            val canvas = Canvas(fresh)
            if (!clear) canvas.drawColor(Color.WHITE)
            canvas.drawBitmap(picture, null, Rect(0, 0, fresh.width, fresh.height), null)
            fresh.setHasAlpha(clear)
            dir.mkdirs()
            val file = File(dir, "${System.nanoTime()}.${if (clear) "png" else "jpg"}")
            val format = if (clear) Bitmap.CompressFormat.PNG else Bitmap.CompressFormat.JPEG
            val done = file.outputStream().use { fresh.compress(format, quality, it) }
            fresh.recycle()
            if (!done) {
                file.delete()
                return null
            }
            return file
        } catch (e: Throwable) {
            return null
        }
    }

    /**
     * A copy of the picture in the file at [path] to send in its place: no
     * larger than [side] pixels along its longer edge, the right way up,
     * and with nothing of the original file in it but what it shows.
     * Returns where the copy is, in [dir], or null if there is none.
     */
    fun clean(path: String, dir: File, side: Int, quality: Int): String? {
        val picture = decode(path, side.coerceIn(16, 4096), MOST_PIXELS) ?: return null
        val file = write(picture, dir, quality.coerceIn(1, 100))
        picture.recycle()
        return file?.path
    }
}

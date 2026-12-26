package io.nativesystems.kast

/**
 * The name of a file, before it is given to Android or to another app.
 *
 * A name comes from a contact, with the file they sent, or from another app,
 * with what it shares. It is checked on the Dart side too, but this is the
 * side that hands it to the system, and it trusts nothing it is given. What
 * comes out names one file in one folder, shows what it is, and fits:
 *
 * - no folders: only what follows the last slash or backslash is kept, so a
 *   name cannot lead out of where the file is put;
 * - nothing that is not seen: control characters, and the formatting ones
 *   that turn the direction of writing and can make `exe.txt` out of
 *   `txt.exe` on the screen;
 * - none of the characters a file system refuses or reads as something else;
 * - no dots or spaces at either end, so it is neither hidden nor without its
 *   ending;
 * - at most [MOST_BYTES] bytes, the ending kept.
 */
object Names {
    /** What a name may take up, in UTF-8: file systems allow 255 bytes */
    const val MOST_BYTES = 200

    /** No ending longer than this, the dot included, is kept as one */
    private const val MOST_ENDING = 16

    /** More than this is not even looked at */
    private const val MOST_GIVEN = 1024

    private const val REFUSED = "/\\:*?\"<>|"

    fun safe(given: String?): String {
        val whole = (given ?: "")
            .substringAfterLast('/')
            .substringAfterLast('\\')
        // Of a name without end, the start and the end: the end may be
        // its ending
        val last = if (whole.length <= MOST_GIVEN) {
            whole
        } else {
            whole.take(MOST_GIVEN - 4 * MOST_ENDING) + whole.takeLast(4 * MOST_ENDING)
        }
        val kept = StringBuilder()
        var at = 0
        while (at < last.length) {
            val c = last.codePointAt(at)
            at += Character.charCount(c)
            if (unseen(c)) continue
            if (c < 0x80 && REFUSED.indexOf(c.toChar()) >= 0) {
                kept.append('_')
            } else {
                kept.appendCodePoint(c)
            }
        }
        val name = kept.toString().trim { it == ' ' || it == '.' || it == '\u00A0' }
        if (name.isEmpty()) return "file"
        val dot = name.lastIndexOf('.')
        val ending = if (dot > 0 && name.length - dot <= MOST_ENDING) name.substring(dot) else ""
        var stem = name.substring(0, name.length - ending.length)
        while (stem.isNotEmpty() && bytes(stem + ending) > MOST_BYTES) {
            // One character less, never half of one
            stem = stem.substring(0, stem.offsetByCodePoints(stem.length, -1))
        }
        stem = stem.trimEnd { it == ' ' || it == '.' || it == '\u00A0' }
        return if (stem.isEmpty()) "file$ending" else stem + ending
    }

    private fun bytes(text: String): Int = text.toByteArray(Charsets.UTF_8).size

    /** Whether a character has no shape of its own, or is half of one */
    private fun unseen(c: Int): Boolean = when (Character.getType(c)) {
        Character.CONTROL.toInt(),
        Character.FORMAT.toInt(),
        Character.LINE_SEPARATOR.toInt(),
        Character.PARAGRAPH_SEPARATOR.toInt(),
        Character.SURROGATE.toInt(),
        Character.PRIVATE_USE.toInt(),
        Character.UNASSIGNED.toInt() -> true
        else -> false
    }
}

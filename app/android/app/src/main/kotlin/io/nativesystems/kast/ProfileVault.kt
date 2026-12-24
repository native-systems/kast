package io.nativesystems.kast

import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import java.nio.ByteBuffer
import java.security.KeyStore
import java.security.SecureRandom
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

/**
 * Encrypts the saved profile, which holds the conversations and their keys.
 *
 * The profile is encrypted with AES-256-GCM under a data key. The data key is
 * stored beside it, itself encrypted under a key that the Android Keystore
 * generates and never gives out, so the file is of no use off this device.
 *
 * Layout: "KP1", the wrapped data key (12-byte nonce, 48 bytes), then the
 * profile (12-byte nonce, ciphertext and tag).
 */
object ProfileVault {
    private const val ALIAS = "kast_profile"
    private const val AES = "AES/GCM/NoPadding"
    private val MAGIC = "KP1".toByteArray()
    private const val WRAPPED = 12 + 32 + 16

    // The data key and its wrapped form, kept so that a save needs no
    // round trip to the Keystore
    private var dataKey: SecretKey? = null
    private var wrapped: ByteArray? = null
    private val random = SecureRandom()

    private fun master(): SecretKey {
        val store = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        (store.getKey(ALIAS, null) as SecretKey?)?.let { return it }
        return KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore").run {
            init(
                KeyGenParameterSpec.Builder(
                    ALIAS,
                    KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT,
                )
                    .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                    .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                    .setKeySize(256)
                    .build()
            )
            generateKey()
        }
    }

    @Synchronized
    fun seal(plain: ByteArray): ByteArray {
        if (dataKey == null) {
            val raw = ByteArray(32).also(random::nextBytes)
            // The Keystore picks the nonce for its own key
            val cipher = Cipher.getInstance(AES).apply { init(Cipher.ENCRYPT_MODE, master()) }
            wrapped = cipher.iv + cipher.doFinal(raw)
            dataKey = SecretKeySpec(raw, "AES")
        }
        val nonce = ByteArray(12).also(random::nextBytes)
        val cipher = Cipher.getInstance(AES).apply {
            init(Cipher.ENCRYPT_MODE, dataKey, GCMParameterSpec(128, nonce))
            updateAAD(MAGIC)
        }
        val body = cipher.doFinal(plain)
        return ByteBuffer.allocate(MAGIC.size + WRAPPED + nonce.size + body.size)
            .put(MAGIC).put(wrapped).put(nonce).put(body).array()
    }

    @Synchronized
    fun open(sealed: ByteArray): ByteArray {
        require(sealed.size > MAGIC.size + WRAPPED + 12 + 16) { "too short" }
        require(sealed.copyOfRange(0, MAGIC.size).contentEquals(MAGIC)) { "not a Kast profile" }
        val wrap = sealed.copyOfRange(MAGIC.size, MAGIC.size + WRAPPED)
        val key = dataKey?.takeIf { wrap.contentEquals(wrapped) } ?: run {
            val cipher = Cipher.getInstance(AES).apply {
                init(Cipher.DECRYPT_MODE, master(), GCMParameterSpec(128, wrap, 0, 12))
            }
            SecretKeySpec(cipher.doFinal(wrap, 12, wrap.size - 12), "AES")
        }
        val at = MAGIC.size + WRAPPED
        val cipher = Cipher.getInstance(AES).apply {
            init(Cipher.DECRYPT_MODE, key, GCMParameterSpec(128, sealed, at, 12))
            updateAAD(MAGIC)
        }
        val plain = cipher.doFinal(sealed, at + 12, sealed.size - at - 12)
        dataKey = key
        wrapped = wrap
        return plain
    }
}

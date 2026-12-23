// SPDX-License-Identifier: AGPL-3.0-or-later
package space.opensocial.rarounic

import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Base64
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.security.KeyStore
import java.security.SecureRandom
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/**
 * Shared hardware-backed AndroidKeyStore bridge registered on both the foreground
 * [MainActivity] engine and the background [RarounicUnifiedPushService] engine so
 * UnifiedPush wake-ups can securely read OAuth credentials even when the UI is closed.
 */
object RarounicKeystoreHelper {
    private const val CHANNEL = "space.opensocial.rarounic/keystore"
    private const val KEYSTORE_PROVIDER = "AndroidKeyStore"
    private const val KEY_ALIAS = "rarounic_vault_kek_v1"
    private const val PREFS_NAME = "rarounic_secure_keystore"
    private const val PREF_WRAPPED_MASTER = "wrapped_master_key_v1"
    private const val PREF_WRAPPED_IV = "wrapped_master_iv_v1"

    fun registerChannel(flutterEngine: FlutterEngine, context: Context) {
        val appContext = context.applicationContext
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL)
            .setMethodCallHandler { call, result ->
                if (call.method == "getOrCreateMasterKey") {
                    try {
                        result.success(getOrCreateMasterKeyBase64(appContext))
                    } catch (e: Exception) {
                        result.error("KEYSTORE_ERROR", e.message ?: "AndroidKeyStore failure", null)
                    }
                } else {
                    result.notImplemented()
                }
            }
    }

    private fun getOrCreateKeystoreKey(): SecretKey {
        val ks = KeyStore.getInstance(KEYSTORE_PROVIDER)
        ks.load(null)
        val existing = ks.getKey(KEY_ALIAS, null) as? SecretKey
        if (existing != null) return existing

        val keyGen = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, KEYSTORE_PROVIDER)
        val spec = KeyGenParameterSpec.Builder(
            KEY_ALIAS,
            KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT
        )
            .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
            .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
            .setKeySize(256)
            .build()
        keyGen.init(spec)
        return keyGen.generateKey()
    }

    @Synchronized
    private fun getOrCreateMasterKeyBase64(context: Context): String {
        val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        val wrappedB64 = prefs.getString(PREF_WRAPPED_MASTER, null)
        val ivB64 = prefs.getString(PREF_WRAPPED_IV, null)
        val kek = getOrCreateKeystoreKey()

        if (wrappedB64 != null && ivB64 != null) {
            try {
                val cipher = Cipher.getInstance("AES/GCM/NoPadding")
                val spec = GCMParameterSpec(128, Base64.decode(ivB64, Base64.NO_WRAP))
                cipher.init(Cipher.DECRYPT_MODE, kek, spec)
                val rawMaster = cipher.doFinal(Base64.decode(wrappedB64, Base64.NO_WRAP))
                if (rawMaster.size == 32) {
                    return Base64.encodeToString(rawMaster, Base64.NO_WRAP)
                }
            } catch (_: Exception) {
                // Keystore invalidated (e.g. device wipe/reinstall): generate a fresh key below
            }
        }

        val masterBytes = ByteArray(32)
        SecureRandom().nextBytes(masterBytes)

        val encCipher = Cipher.getInstance("AES/GCM/NoPadding")
        encCipher.init(Cipher.ENCRYPT_MODE, kek)
        val encrypted = encCipher.doFinal(masterBytes)
        val iv = encCipher.iv

        prefs.edit()
            .putString(PREF_WRAPPED_MASTER, Base64.encodeToString(encrypted, Base64.NO_WRAP))
            .putString(PREF_WRAPPED_IV, Base64.encodeToString(iv, Base64.NO_WRAP))
            .apply()

        return Base64.encodeToString(masterBytes, Base64.NO_WRAP)
    }
}

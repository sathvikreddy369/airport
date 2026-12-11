package com.sathvik.transfer

import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Base64
import org.json.JSONObject
import java.security.KeyStore
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

data class PairedMac(
    val host: String,
    val port: Int,
    val fingerprint256: String,
    val deviceId: String,
    val deviceToken: String,
    val deviceName: String,
) {
    fun baseUrl(): String = "https://$host:$port"
}

object PairingStore {
    private const val PREFS_NAME = "transfer_pairing_prefs"
    private const val KEY_PAYLOAD = "paired_mac_enc"
    private const val KEY_ALIAS = "transfer_pairing_aes_key"
    private const val ANDROID_KEYSTORE = "AndroidKeyStore"

    private fun getOrCreateKey(): SecretKey {
        val ks = KeyStore.getInstance(ANDROID_KEYSTORE).apply { load(null) }
        val existing = ks.getKey(KEY_ALIAS, null) as? SecretKey
        if (existing != null) return existing

        val keyGen = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, ANDROID_KEYSTORE)
        keyGen.init(
            KeyGenParameterSpec.Builder(
                KEY_ALIAS,
                KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT
            )
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .setKeySize(256)
                .build()
        )
        return keyGen.generateKey()
    }

    fun save(context: Context, paired: PairedMac) {
        val json = JSONObject().apply {
            put("host", paired.host)
            put("port", paired.port)
            put("fingerprint256", paired.fingerprint256)
            put("deviceId", paired.deviceId)
            put("deviceToken", paired.deviceToken)
            put("deviceName", paired.deviceName)
        }.toString()

        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, getOrCreateKey())
        val iv = cipher.iv
        val ciphertext = cipher.doFinal(json.toByteArray(Charsets.UTF_8))

        val blob = JSONObject().apply {
            put("iv", Base64.encodeToString(iv, Base64.NO_WRAP))
            put("ct", Base64.encodeToString(ciphertext, Base64.NO_WRAP))
        }.toString()

        context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            .edit()
            .putString(KEY_PAYLOAD, blob)
            .apply()
    }

    fun load(context: Context): PairedMac? {
        val blobStr = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            .getString(KEY_PAYLOAD, null) ?: return null

        return try {
            val blob = JSONObject(blobStr)
            val iv = Base64.decode(blob.getString("iv"), Base64.NO_WRAP)
            val ct = Base64.decode(blob.getString("ct"), Base64.NO_WRAP)

            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(Cipher.DECRYPT_MODE, getOrCreateKey(), GCMParameterSpec(128, iv))
            val plain = String(cipher.doFinal(ct), Charsets.UTF_8)
            val json = JSONObject(plain)
            PairedMac(
                host = json.getString("host"),
                port = json.getInt("port"),
                fingerprint256 = json.getString("fingerprint256"),
                deviceId = json.getString("deviceId"),
                deviceToken = json.getString("deviceToken"),
                deviceName = json.optString("deviceName", "Android"),
            )
        } catch (_: Exception) {
            null
        }
    }

    fun clear(context: Context) {
        context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            .edit()
            .remove(KEY_PAYLOAD)
            .apply()
    }
}

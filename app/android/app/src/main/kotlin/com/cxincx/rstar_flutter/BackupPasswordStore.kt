package com.cxincx.rstar_flutter

import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Base64
import java.security.KeyStore
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/**
 * 备份密码持久化（ADR-0070）：框架 AndroidKeyStore 生成不可导出的 AES-256
 * 密钥，密码用该密钥经 AES/GCM 加密后把密文与 IV 存 SharedPreferences。
 *
 * - 不新增依赖（只用 `java.security` / `javax.crypto`）；
 * - 不要求用户认证，后台自动备份才能解密；
 * - 不写 configs/SQLite/日志，避免随 `.db` / `.rstar` 导出；
 * - 密钥失效（换机/Keystore 丢失）时清掉密文并返回 `keystore_invalid`，
 *   由 Dart 提示重新设置，绝不降级明文。
 */
object BackupPasswordStore {
    private const val PREFS = "rstar_backup_password"
    private const val KEY_CIPHERTEXT = "ciphertext"
    private const val KEY_IV = "iv"
    private const val KEY_VERSION = "version"
    private const val ALIAS = "rstar_backup_password_v1"
    private const val KEYSTORE = "AndroidKeyStore"
    private const val TRANSFORMATION = "AES/GCM/NoPadding"
    private const val GCM_TAG_BITS = 128
    private const val VERSION = 1

    /** 状态：`has` = 存在可解密的密码；`error` 非空 = 密码子系统不可用。 */
    fun status(context: Context): Map<String, Any> {
        val prefs = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        val cipherText = prefs.getString(KEY_CIPHERTEXT, null)
        val iv = prefs.getString(KEY_IV, null)
        if (cipherText.isNullOrEmpty() || iv.isNullOrEmpty()) {
            return mapOf("has" to false, "error" to "")
        }
        return try {
            decrypt(cipherText, iv)
            mapOf("has" to true, "error" to "")
        } catch (_: Exception) {
            // 换机/系统恢复带走了 prefs 但没带走 Keystore 密钥：密文不可用。
            clearInternal(context)
            mapOf("has" to false, "error" to "keystore_invalid")
        }
    }

    /** 保存/覆盖密码；失败返回 false。 */
    fun setPassword(context: Context, password: String): Boolean {
        if (password.isEmpty()) return false
        return try {
            val key = getOrCreateKey()
            val cipher = Cipher.getInstance(TRANSFORMATION)
            cipher.init(Cipher.ENCRYPT_MODE, key)
            val encrypted = cipher.doFinal(password.toByteArray(Charsets.UTF_8))
            val prefs = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            prefs.edit()
                .putString(
                    KEY_CIPHERTEXT,
                    Base64.encodeToString(encrypted, Base64.NO_WRAP)
                )
                .putString(KEY_IV, Base64.encodeToString(cipher.iv, Base64.NO_WRAP))
                .putInt(KEY_VERSION, VERSION)
                .apply()
            true
        } catch (_: Exception) {
            false
        }
    }

    /** 读取密码明文；不存在或不可解密返回 null（失败时清掉失效密文）。 */
    fun getPassword(context: Context): String? {
        val prefs = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        val cipherText = prefs.getString(KEY_CIPHERTEXT, null)
        val iv = prefs.getString(KEY_IV, null)
        if (cipherText.isNullOrEmpty() || iv.isNullOrEmpty()) return null
        return try {
            decrypt(cipherText, iv)
        } catch (_: Exception) {
            clearInternal(context)
            null
        }
    }

    /** 清除密码：删 prefs 条目与 Keystore 别名。 */
    fun clearPassword(context: Context): Boolean = try {
        clearInternal(context)
        true
    } catch (_: Exception) {
        false
    }

    private fun clearInternal(context: Context) {
        context.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit().clear().apply()
        try {
            val keyStore = KeyStore.getInstance(KEYSTORE).apply { load(null) }
            if (keyStore.containsAlias(ALIAS)) keyStore.deleteEntry(ALIAS)
        } catch (_: Exception) {
            // Keystore 本身不可用时，密文已清掉即可。
        }
    }

    private fun decrypt(cipherTextB64: String, ivB64: String): String {
        val key = loadKey() ?: throw IllegalStateException("keystore key missing")
        val cipher = Cipher.getInstance(TRANSFORMATION)
        cipher.init(
            Cipher.DECRYPT_MODE,
            key,
            GCMParameterSpec(
                GCM_TAG_BITS,
                Base64.decode(ivB64, Base64.NO_WRAP)
            )
        )
        val plain = cipher.doFinal(Base64.decode(cipherTextB64, Base64.NO_WRAP))
        return String(plain, Charsets.UTF_8)
    }

    private fun loadKey(): SecretKey? {
        val keyStore = KeyStore.getInstance(KEYSTORE).apply { load(null) }
        return (keyStore.getEntry(ALIAS, null) as? KeyStore.SecretKeyEntry)?.secretKey
    }

    private fun getOrCreateKey(): SecretKey {
        loadKey()?.let { return it }
        val generator = KeyGenerator.getInstance(
            KeyProperties.KEY_ALGORITHM_AES,
            KEYSTORE
        )
        val spec = KeyGenParameterSpec.Builder(
            ALIAS,
            KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT
        )
            .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
            .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
            .setKeySize(256)
            .setRandomizedEncryptionRequired(true)
            // 不要求认证：后台自动备份需要在无人值守时解密。
            .setUserAuthenticationRequired(false)
            .build()
        generator.init(spec)
        return generator.generateKey()
    }
}

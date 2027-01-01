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
 * 多槽位 Keystore 凭据存储（备份密码 / 阿里云盘 token / WebDAV 凭据）。
 *
 * 槽位映射与异常分类在 [SecureSecretSlots]：每槽独立 prefs 与 alias；单槽清除
 * 或失效绝不影响其它槽；只有确认密钥缺失/AEAD 校验失败/永久失效时才清除该槽
 * 密文并返回 `keystore_invalid`，瞬时 Keystore 异常保留密文并返回
 * `unavailable`。
 */
object SecureSecretStore {
    private const val KEYSTORE = "AndroidKeyStore"
    private const val TRANSFORMATION = "AES/GCM/NoPadding"
    private const val GCM_TAG_BITS = 128
    private const val KEY_CIPHERTEXT = "ciphertext"
    private const val KEY_IV = "iv"
    private const val KEY_VERSION = "version"
    private const val VERSION = 1

    private class MissingKeyException : IllegalStateException("keystore key missing")

    /** 状态：`has` = 存在可解密的值；`error` 非空 = 该槽不可用。 */
    fun status(context: Context, slot: String): Map<String, Any> {
        val prefsName = SecureSecretSlots.prefsFor(slot)
            ?: return mapOf(
                "has" to false,
                "error" to SecureSecretSlots.ERROR_UNKNOWN_SLOT
            )
        val prefs = context.getSharedPreferences(prefsName, Context.MODE_PRIVATE)
        val cipherText = prefs.getString(KEY_CIPHERTEXT, null)
        val iv = prefs.getString(KEY_IV, null)
        if (cipherText.isNullOrEmpty() || iv.isNullOrEmpty()) {
            return mapOf("has" to false, "error" to "")
        }
        return try {
            decrypt(slot, cipherText, iv)
            mapOf("has" to true, "error" to "")
        } catch (e: Exception) {
            val failure = SecureSecretSlots.classifyDecryptFailure(
                e.javaClass.name,
                e is MissingKeyException
            )
            if (SecureSecretSlots.shouldClearSlot(failure)) {
                // 换机/恢复带走了 prefs 但没带走 Keystore 密钥：只清该槽。
                clearSlotInternal(context, slot)
                mapOf("has" to false, "error" to failure)
            } else {
                // 瞬时异常保留密文，下次重试仍可解密。
                mapOf("has" to false, "error" to failure)
            }
        }
    }

    /** 保存/覆盖槽位值；未知槽/空值/加密失败返回 false。 */
    fun set(context: Context, slot: String, value: String): Boolean {
        if (value.isEmpty()) return false
        val prefsName = SecureSecretSlots.prefsFor(slot) ?: return false
        val alias = SecureSecretSlots.aliasFor(slot) ?: return false
        return try {
            val key = getOrCreateKey(alias)
            val cipher = Cipher.getInstance(TRANSFORMATION)
            cipher.init(Cipher.ENCRYPT_MODE, key)
            val encrypted = cipher.doFinal(value.toByteArray(Charsets.UTF_8))
            val prefs = context.getSharedPreferences(prefsName, Context.MODE_PRIVATE)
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

    /** 读取槽位明文；不存在/不可解密/未知槽返回 null。 */
    fun get(context: Context, slot: String): String? {
        val prefsName = SecureSecretSlots.prefsFor(slot) ?: return null
        val prefs = context.getSharedPreferences(prefsName, Context.MODE_PRIVATE)
        val cipherText = prefs.getString(KEY_CIPHERTEXT, null)
        val iv = prefs.getString(KEY_IV, null)
        if (cipherText.isNullOrEmpty() || iv.isNullOrEmpty()) return null
        return try {
            decrypt(slot, cipherText, iv)
        } catch (e: Exception) {
            val failure = SecureSecretSlots.classifyDecryptFailure(
                e.javaClass.name,
                e is MissingKeyException
            )
            if (SecureSecretSlots.shouldClearSlot(failure)) {
                clearSlotInternal(context, slot)
            }
            null
        }
    }

    /** 只清除指定槽位；未知槽返回 false。 */
    fun clear(context: Context, slot: String): Boolean {
        if (!SecureSecretSlots.isKnown(slot)) return false
        return try {
            clearSlotInternal(context, slot)
            true
        } catch (_: Exception) {
            false
        }
    }

    private fun clearSlotInternal(context: Context, slot: String) {
        val prefsName = SecureSecretSlots.prefsFor(slot) ?: return
        val alias = SecureSecretSlots.aliasFor(slot)
        context.getSharedPreferences(prefsName, Context.MODE_PRIVATE)
            .edit()
            .clear()
            .apply()
        if (alias != null) {
            try {
                val keyStore = KeyStore.getInstance(KEYSTORE).apply { load(null) }
                if (keyStore.containsAlias(alias)) keyStore.deleteEntry(alias)
            } catch (_: Exception) {
                // Keystore 本身不可用时，本槽密文已清掉即可，其它槽不动。
            }
        }
    }

    private fun decrypt(slot: String, cipherTextB64: String, ivB64: String): String {
        val alias = SecureSecretSlots.aliasFor(slot)
            ?: throw MissingKeyException()
        val key = loadKey(alias) ?: throw MissingKeyException()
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

    private fun loadKey(alias: String): SecretKey? {
        val keyStore = KeyStore.getInstance(KEYSTORE).apply { load(null) }
        return (keyStore.getEntry(alias, null) as? KeyStore.SecretKeyEntry)?.secretKey
    }

    private fun getOrCreateKey(alias: String): SecretKey {
        loadKey(alias)?.let { return it }
        val generator = KeyGenerator.getInstance(
            KeyProperties.KEY_ALGORITHM_AES,
            KEYSTORE
        )
        val spec = KeyGenParameterSpec.Builder(
            alias,
            KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT
        )
            .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
            .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
            .setKeySize(256)
            .setRandomizedEncryptionRequired(true)
            // 不要求认证：后台自动备份/照片同步需要在无人值守时解密。
            .setUserAuthenticationRequired(false)
            .build()
        generator.init(spec)
        return generator.generateKey()
    }
}

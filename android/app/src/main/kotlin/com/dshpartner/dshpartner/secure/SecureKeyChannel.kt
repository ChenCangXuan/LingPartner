package com.dshpartner.dshpartner.secure

import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Log
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.security.KeyStore
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/**
 * 壳侧密钥通道（契约 `01` §1.6.2）。
 *
 * ## 契约要求的三条
 *
 * 1. **明文只进加密通道，落盘为密文**；
 * 2. **界面不回显全文**（由 Dart 侧负责，本通道只返回原值）；
 * 3. **不进任何日志、导出 bundle、审计文件**。
 *
 * ## 实现选型：Android Keystore + AES/GCM
 *
 * 密钥本身**永不离开 Keystore**（`KeyGenParameterSpec` 生成的是硬件/软件保护的
 * 不可导出密钥）；密文存 SharedPreferences。
 *
 * 为什么不用 `EncryptedSharedPreferences`：它依赖 androidx.security-crypto，
 * 而那条依赖在 2024 年后不再维护（上游 README 明示建议迁走）。手工 GCM
 * 的代码量只有几十行，且**算法与 IV 处理在代码里一眼可读**——出问题时能查，
 * 而封装库出问题只能等上游修。
 *
 * ## IV 必须每次随机并随密文一起存
 *
 * 固定 IV 会让同一明文加密出同一密文（GCM 下这是灾难性错误，会直接泄露
 * 明文异或关系）。所以存储格式是 `版本号(1B) | IV(12B) | 密文+GCM tag`。
 *
 * ## 失败一律返回稳定码，不抛回 Dart
 *
 * Keystore 在部分 ROM 上会因系统升级/恢复出厂而失效（`KeyPermanentlyInvalidated`）。
 * 那时读取必须返回「没有密钥」而不是崩——用户在设置页重填一次即可。
 */
class SecureKeyChannel : MethodChannel.MethodCallHandler {

    private var channel: MethodChannel? = null
    @Volatile private var appContext: Context? = null

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "readOwnerCapsule" -> result.success(appContext?.let { com.dshpartner.dshpartner.EditionPolicy.readCapsule(it) })
            "read" -> result.success(read(call.argument<String>("key")))
            "write" -> {
                val key = call.argument<String>("key")
                val value = call.argument<String>("value")
                if (key == null || value == null) {
                    result.success(fail("bad-arguments"))
                } else {
                    result.success(write(key, value))
                }
            }
            "delete" -> result.success(delete(call.argument<String>("key")))
            "isSupported" -> result.success(mapOf("ok" to true, "supported" to isSupported()))
            else -> result.notImplemented()
        }
    }

    private fun read(key: String?): Map<String, Any?> {
        if (key.isNullOrEmpty()) return fail("bad-arguments")
        val ctx = appContext ?: return fail("context-unavailable")
        val stored = try {
            if (requiresDurable(key)) critical(ctx).read(key) else prefs(ctx).getString(key, null)
        } catch (_: java.io.IOException) {
            return fail("critical-read-failed")
        }
            // **null 表示「没配过」，空串表示「配了一个空值」**——两者不能混
            // （契约对 RouterSecretStore.read 的要求）。这里如实回 null。
            ?: return mapOf("ok" to true, "value" to null)
        val plain = decrypt(stored)
            ?: return fail("decrypt-failed")
        return mapOf("ok" to true, "value" to plain)
    }

    private fun write(key: String, value: String): Map<String, Any?> {
        val ctx = appContext ?: return fail("context-unavailable")
        if (key.isEmpty()) return fail("bad-arguments")
        val encrypted = encrypt(value) ?: return fail(encryptError ?: "encrypt-failed")
        if (requiresDurable(key)) {
            try {
                critical(ctx).put(key, encrypted)
            } catch (_: java.io.IOException) {
                return fail("critical-write-failed")
            }
            return mapOf("ok" to true, "durable" to true)
        }
        prefs(ctx).edit().putString(key, encrypted).apply()
        return mapOf("ok" to true)
    }

    private fun delete(key: String?): Map<String, Any?> {
        if (key.isNullOrEmpty()) return fail("bad-arguments")
        val ctx = appContext ?: return fail("context-unavailable")
        if (requiresDurable(key)) {
            try {
                critical(ctx).delete(key)
            } catch (_: java.io.IOException) {
                return fail("critical-delete-failed")
            }
            return mapOf("ok" to true, "durable" to true)
        }
        prefs(ctx).edit().remove(key).apply()
        return mapOf("ok" to true)
    }

    private fun requiresDurable(key: String) =
        key == "personal.settings.v1" || key.startsWith("owner.config.") || key.startsWith("router.settings.atomic.v1.")

    private fun critical(ctx: Context) =
        CriticalSecretRecords(java.io.File(ctx.noBackupFilesDir, "critical-secrets-v1"))

    private fun prefs(ctx: Context) =
        ctx.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)

    // ------------------------------------------------------------------
    // 加解密
    // ------------------------------------------------------------------

    private fun secretKey(): SecretKey? {
        return try {
            val store = KeyStore.getInstance(KEYSTORE).apply { load(null) }
            (store.getEntry(KEY_ALIAS, null) as? KeyStore.SecretKeyEntry)?.secretKey
                ?: generateKey()
        } catch (error: Throwable) {
            Log.w(TAG, "secretKey failed type=${error.javaClass.simpleName}")
            null
        }
    }

    private fun generateKey(): SecretKey? {
        return try {
            val spec = KeyGenParameterSpec.Builder(
                KEY_ALIAS,
                KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT,
            )
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                // **不要求用户认证**：伙伴要在后台被叫起时读密钥，
                // 每次弹指纹会让「轻点宠物说话」变成两步操作。
                // 威胁模型是「本机其他应用读不到」，不覆盖「拿到已解锁设备的人」。
                .setUserAuthenticationRequired(false)
                .build()
            val generator = KeyGenerator.getInstance(
                KeyProperties.KEY_ALGORITHM_AES,
                KEYSTORE,
            )
            generator.init(spec)
            generator.generateKey()
        } catch (error: Throwable) {
            Log.w(TAG, "generateKey failed type=${error.javaClass.simpleName}")
            null
        }
    }

    private var encryptError: String? = null

    private fun encrypt(plain: String): String? {
        encryptError = null
        return try {
            val key = secretKey() ?: run {
                encryptError = "keystore-unavailable"
                return null
            }
            val cipher = Cipher.getInstance(TRANSFORMATION)
            cipher.init(Cipher.ENCRYPT_MODE, key)
            val iv = cipher.iv
            val body = cipher.doFinal(plain.toByteArray(Charsets.UTF_8))
            // 版本号留扩展位（未来换算法时能识别旧密文）。
            val raw = ByteArray(1 + iv.size + body.size)
            raw[0] = FORMAT_VERSION
            System.arraycopy(iv, 0, raw, 1, iv.size)
            System.arraycopy(body, 0, raw, 1 + iv.size, body.size)
            android.util.Base64.encodeToString(raw, android.util.Base64.NO_WRAP)
        } catch (error: Throwable) {
            encryptError = when (error.javaClass.simpleName) {
                "KeyPermanentlyInvalidatedException" -> "key-invalidated"
                else -> "encrypt-failed"
            }
            Log.w(TAG, "encrypt failed type=${error.javaClass.simpleName}")
            null
        }
    }

    private fun decrypt(stored: String): String? {
        return try {
            val raw = android.util.Base64.decode(stored, android.util.Base64.NO_WRAP)
            if (raw.isEmpty() || raw[0] != FORMAT_VERSION) return null
            val iv = raw.copyOfRange(1, 1 + IV_BYTES)
            val body = raw.copyOfRange(1 + IV_BYTES, raw.size)
            val key = secretKey() ?: return null
            val cipher = Cipher.getInstance(TRANSFORMATION)
            cipher.init(
                Cipher.DECRYPT_MODE,
                key,
                GCMParameterSpec(GCM_TAG_BITS, iv),
            )
            String(cipher.doFinal(body), Charsets.UTF_8)
        } catch (error: Throwable) {
            // 解不开就当作没有。**不抛**：KeyStore 失效是系统级事件，
            // 让它在 Dart 侧变成可读的「还没有密钥」比让 App 崩掉好。
            Log.w(TAG, "decrypt failed type=${error.javaClass.simpleName}")
            null
        }
    }

    private fun isSupported(): Boolean = try {
        KeyStore.getInstance(KEYSTORE).apply { load(null) }
        true
    } catch (_: Throwable) {
        false
    }

    private fun fail(code: String) = mapOf("ok" to false, "code" to code)

    companion object {
        const val CHANNEL = "dshpartner/secure_key"
        private const val TAG = "SecureKeyChannel"
        private const val KEYSTORE = "AndroidKeyStore"
        private const val KEY_ALIAS = "dshpartner.router.secrets.v1"
        private const val PREFS_NAME = "dshpartner_secure"
        private const val TRANSFORMATION = "AES/GCM/NoPadding"
        private const val IV_BYTES = 12
        private const val GCM_TAG_BITS = 128
        private const val FORMAT_VERSION: Byte = 1

        fun register(messenger: io.flutter.plugin.common.BinaryMessenger): SecureKeyChannel {
            val instance = SecureKeyChannel()
            val channel = MethodChannel(
                messenger, CHANNEL, io.flutter.plugin.common.StandardMethodCodec.INSTANCE,
                messenger.makeBackgroundTaskQueue()
            )
            channel.setMethodCallHandler(instance)
            instance.channel = channel
            return instance
        }
    }

    fun setContext(context: Context) {
        appContext = context
    }

    fun detach() {
        channel?.setMethodCallHandler(null)
        channel = null
        appContext = null
    }
}

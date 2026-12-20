package com.mystyle.purelive.astra

import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.StandardMethodCodec
import java.security.KeyStore
import java.security.UnrecoverableKeyException
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

internal class DeviceVault(messenger: BinaryMessenger) {
    private val channel = MethodChannel(
        messenger, "astra/vault", StandardMethodCodec.INSTANCE, messenger.makeBackgroundTaskQueue()
    )
    private val alias = "purelive.astra.private.v1"

    init {
        channel.setMethodCallHandler { call, result ->
            val sealer = when (call.method) {
                "seal" -> true
                "open" -> false
                else -> return@setMethodCallHandler result.notImplemented()
            }
            try {
                val aad = requireNotNull(call.argument<ByteArray>("binding"))
                val input = requireNotNull(call.argument<ByteArray>("data"))
                require(aad.size in 1..4096 && input.size <= 1114112)
                result.success(if (sealer) seal(aad, input) else open(aad, input))
            } catch (e: Exception) {
                // Report the concrete reason so the client can name it instead of
                // collapsing every failure into one opaque message.
                result.error("vault", reason(e), null)
            }
        }
    }

    /**
     * Encryption may repair a key the platform can no longer use: a keystore
     * entry that survived a lock-screen change, an OS upgrade or a restore can
     * stay listed while getKey fails for it forever, and a device that refuses
     * AES-256 in the keystore cannot create the entry at all. Neither case may
     * make saving accounts impossible, so the first seal after such damage
     * rebuilds the key once and retries. Decryption never rebuilds: that would
     * destroy the records the old key still protects.
     */
    private fun seal(aad: ByteArray, input: ByteArray): ByteArray = try {
        encrypt(secret(create = true), aad, input)
    } catch (_: Exception) {
        encrypt(renew(), aad, input)
    }

    private fun open(aad: ByteArray, input: ByteArray): ByteArray {
        require(input.size >= 28)
        val aes = Cipher.getInstance("AES/GCM/NoPadding")
        aes.init(Cipher.DECRYPT_MODE, secret(create = false), GCMParameterSpec(128, input, 0, 12))
        aes.updateAAD(aad)
        return aes.doFinal(input, 12, input.size - 12)
    }

    private fun encrypt(key: SecretKey, aad: ByteArray, input: ByteArray): ByteArray {
        val aes = Cipher.getInstance("AES/GCM/NoPadding")
        aes.init(Cipher.ENCRYPT_MODE, key)
        aes.updateAAD(aad)
        val iv = requireNotNull(aes.iv)
        require(iv.size == 12)
        return iv + aes.doFinal(input)
    }

    private fun reason(e: Exception): String {
        val kind = e.javaClass.simpleName
        val text = e.message?.take(120)?.replace('\n', ' ')
        return if (text.isNullOrBlank()) kind else "$kind: $text"
    }

    private fun keystore(): KeyStore = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }

    /** The stored key, or null when it is missing or permanently unusable. */
    private fun existing(vault: KeyStore): SecretKey? = try {
        vault.getKey(alias, null) as? SecretKey
    } catch (_: UnrecoverableKeyException) {
        null
    } catch (_: Exception) {
        null
    }

    private fun secret(create: Boolean): SecretKey = synchronized(DeviceVault::class.java) {
        val vault = keystore()
        existing(vault) ?: run {
            if (!create) throw IllegalStateException("本机密钥不存在")
            if (vault.containsAlias(alias)) vault.deleteEntry(alias)
            generate(vault)
        }
    }

    private fun renew(): SecretKey = synchronized(DeviceVault::class.java) {
        val vault = keystore()
        if (vault.containsAlias(alias)) vault.deleteEntry(alias)
        generate(vault)
    }

    /**
     * AES-256 is the default, but a few devices reject it for keystore keys.
     * Fall back to AES-128 so the vault still works there.
     */
    private fun generate(vault: KeyStore): SecretKey {
        var last: Exception? = null
        for (size in intArrayOf(256, 128)) {
            try {
                val spec = KeyGenParameterSpec.Builder(alias,
                    KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
                    .setKeySize(size)
                    .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                    .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                    .build()
                KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore").run {
                    init(spec)
                    generateKey()
                }
                return vault.getKey(alias, null) as SecretKey
            } catch (e: Exception) {
                last = e
                try {
                    if (vault.containsAlias(alias)) vault.deleteEntry(alias)
                } catch (_: Exception) {
                }
            }
        }
        throw IllegalStateException("无法创建本机密钥", last)
    }

    fun dispose() = channel.setMethodCallHandler(null)
}

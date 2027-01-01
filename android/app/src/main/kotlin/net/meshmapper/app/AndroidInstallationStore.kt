package net.meshmapper.app

import android.content.Context
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.UserManager
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.security.keystore.UserNotAuthenticatedException
import android.system.ErrnoException
import android.system.Os
import android.system.OsConstants
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.security.KeyFactory
import java.security.KeyPairGenerator
import java.security.KeyStore
import java.security.PrivateKey
import java.security.ProviderException
import java.security.Signature
import java.security.interfaces.ECPublicKey
import java.security.spec.ECGenParameterSpec
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec
import android.security.keystore.KeyInfo as AndroidKeyInfo

internal object InstallationChannel {
    private val serial = Executors.newSingleThreadExecutor()
    private val main = Handler(Looper.getMainLooper())
    private var keys: InstallationKeys? = null

    fun register(context: Context, messenger: BinaryMessenger) {
        MethodChannel(messenger, "net.meshmapper.app/installation").setMethodCallHandler { call, result ->
            serial.execute {
                try {
                    val vault = AndroidInstallationVault(context)
                    val value = when (call.method) {
                        "readRetiredDevKey", "deleteRetiredDevKey" -> {
                            require(call.arguments == null)
                            vault.checkUnlocked()
                            retiredDevKey(context).handle(call.method == "deleteRetiredDevKey")
                        }
                        else -> {
                            val owner = keys ?: InstallationKeys(vault, AndroidInstallationKeys()).also { keys = it }
                            owner.handle(call.method, call.arguments)
                        }
                    }
                    main.post { result.success(value) }
                } catch (error: Exception) {
                    val code = installationCode(error)
                    val details = if (code == "unavailable") installationDiagnostics(error) else null
                    main.post { result.error(code, null, details) }
                }
            }
        }
    }
}

// "unsupported" is never derived from a failure. Only InstallationKeys names
// it, from Keystore's own statement about keys it generated.
internal fun installationCode(error: Exception): String = when (error) {
    is InstallationError -> error.code
    is UserNotAuthenticatedException -> "locked"
    is IllegalArgumentException -> "denied"
    else -> "unavailable"
}

internal class AttestationGenerationFailure(cause: ProviderException) : ProviderException(cause)

// Best-effort device observations, never an attestation result. Only query
// the two named properties on the installation worker, with bounded waits.
private fun readBootProperty(name: String): String? {
    if (Build.VERSION.SDK_INT < 33) return null
    val process = ProcessBuilder("/system/bin/getprop", name).start()
    return try {
        if (process.waitFor(250, TimeUnit.MILLISECONDS) && process.exitValue() == 0)
            process.inputStream.bufferedReader().use { it.readLine() }
        else null
    } finally {
        process.destroy()
    }
}

internal fun bootReport(read: (String) -> String?): Map<String, String> {
    fun value(name: String, vararg allowed: String): String = try {
        read(name)?.takeIf { it in allowed } ?: "unknown"
    } catch (_: Exception) {
        "unknown"
    }
    return mapOf(
        "boot" to value("ro.boot.verifiedbootstate", "green", "yellow", "orange", "red"),
        "locked" to value("ro.boot.flash.locked", "0", "1")
    )
}

// ProviderException can wrap the actionable Keystore error. Only public
// codes and fixed categories cross the channel, never messages or aliases.
internal fun installationDiagnostics(error: Exception): Map<String, Any>? {
    val causes = generateSequence<Throwable>(error) { it.cause }.take(8)
    val generation = error is AttestationGenerationFailure &&
        causes.none { it is UserNotAuthenticatedException || it is SecurityException }
    if (Build.VERSION.SDK_INT >= 33) {
        val cause = causes.filterIsInstance<android.security.KeyStoreException>().firstOrNull()
        if (cause != null) {
            val retry = if (cause.isTransientFailure) cause.retryPolicy
                else android.security.KeyStoreException.RETRY_NEVER
            val details = mapOf("keystore" to cause.numericErrorCode, "retry" to retry)
            if (generation && !cause.requiresUserAuthentication() &&
                cause.numericErrorCode == android.security.KeyStoreException.ERROR_ATTESTATION_KEYS_UNAVAILABLE &&
                retry == android.security.KeyStoreException.RETRY_WITH_EXPONENTIAL_BACKOFF) {
                return details + ("attestationKeysUnavailable" to true) + bootReport(::readBootProperty)
            }
            if (generation && !cause.isTransientFailure && !cause.requiresUserAuthentication() &&
                cause.numericErrorCode != android.security.KeyStoreException.ERROR_PERMISSION_DENIED) {
                return details + ("generationFailed" to true)
            }
            return details
        }
    }
    if (generation) return mapOf("category" to "provider", "generationFailed" to true)
    return when (error) {
        is ProviderException -> mapOf("category" to "provider")
        is IOException -> mapOf("category" to "io")
        else -> null
    }
}

// What Keystore reports for one key. Android 12 and later name a security
// level, earlier releases only say inside secure hardware or not. An unknown
// level is not a statement that the key is in software.
internal fun keyBacking(level: Int?, insideSecureHardware: Boolean): KeyBacking = when {
    level == null -> if (insideSecureHardware) KeyBacking.SECURE else KeyBacking.SOFTWARE_UNPROVEN
    level == KeyProperties.SECURITY_LEVEL_SOFTWARE -> KeyBacking.SOFTWARE
    else -> KeyBacking.SECURE
}

private const val KEYSTORE = "AndroidKeyStore"
private fun keyStore() = KeyStore.getInstance(KEYSTORE).apply { load(null) }

private class AndroidInstallationKeys : InstallationKeyStore {
    override fun generate(alias: String, challenge: ByteArray?) {
        require(!keyStore().containsAlias(alias))
        val spec = KeyGenParameterSpec.Builder(alias, KeyProperties.PURPOSE_SIGN)
            .setAlgorithmParameterSpec(ECGenParameterSpec("secp256r1"))
            .setDigests(KeyProperties.DIGEST_SHA256)
            .setUserAuthenticationRequired(false)
        if (challenge != null) spec.setAttestationChallenge(challenge)
        KeyPairGenerator.getInstance(KeyProperties.KEY_ALGORITHM_EC, KEYSTORE).run {
            initialize(spec.build())
            try {
                generateKeyPair()
            } catch (error: ProviderException) {
                if (challenge == null) throw error
                throw AttestationGenerationFailure(error)
            }
        }
    }

    override fun lookup(alias: String): KeyInfo? {
        val ks = keyStore()
        if (!ks.containsAlias(alias)) return null
        val privateKey = ks.getKey(alias, null) as PrivateKey
        val info = KeyFactory.getInstance(KeyProperties.KEY_ALGORITHM_EC, KEYSTORE)
            .getKeySpec(privateKey, AndroidKeyInfo::class.java)
        require(info.keystoreAlias == alias && info.origin == KeyProperties.ORIGIN_GENERATED &&
            info.keySize == 256 && info.purposes == KeyProperties.PURPOSE_SIGN &&
            KeyProperties.DIGEST_SHA256 in info.digests && !info.isUserAuthenticationRequired)
        return KeyInfo(alias, ks.getCertificate(alias).publicKey as ECPublicKey)
    }

    override fun backing(alias: String): KeyBacking {
        val info = KeyFactory.getInstance(KeyProperties.KEY_ALGORITHM_EC, KEYSTORE)
            .getKeySpec(keyStore().getKey(alias, null) as PrivateKey, AndroidKeyInfo::class.java)
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) keyBacking(info.securityLevel, true)
        else keyBacking(null, @Suppress("DEPRECATION") info.isInsideSecureHardware)
    }

    override fun delete(alias: String) = keyStore().deleteEntry(alias)

    override fun evidence(alias: String): List<ByteArray> {
        val chain = keyStore().getCertificateChain(alias) ?: throw IOException()
        require(chain.first().publicKey.encoded.contentEquals(lookup(alias)!!.publicKey.encoded))
        return chain.map { it.encoded }
    }

    override fun sign(alias: String, bytes: ByteArray): ByteArray =
        Signature.getInstance("SHA256withECDSA").run {
            initSign(keyStore().getKey(alias, null) as PrivateKey)
            update(bytes)
            sign()
        }
}

internal fun sealRecord(key: SecretKey, name: String, bytes: ByteArray): ByteArray =
    Cipher.getInstance("AES/GCM/NoPadding").run {
        init(Cipher.ENCRYPT_MODE, key)
        require(iv.size == 12)
        updateAAD(name.toByteArray())
        iv + doFinal(bytes)
    }

internal fun openRecord(key: SecretKey, name: String, bytes: ByteArray): ByteArray =
    Cipher.getInstance("AES/GCM/NoPadding").run {
        require(bytes.size in 28..196636)
        init(Cipher.DECRYPT_MODE, key, GCMParameterSpec(128, bytes, 0, 12))
        updateAAD(name.toByteArray())
        doFinal(bytes, 12, bytes.size - 12)
    }

internal fun File.confirmedAbsent(): Boolean = try {
    Os.stat(path)
    false
} catch (e: ErrnoException) {
    if (e.errno != OsConstants.ENOENT) throw e
    true
}

private class AndroidInstallationVault(private val context: Context) : InstallationVault {
    override fun checkUnlocked() {
        if (!context.getSystemService(UserManager::class.java).isUserUnlocked) throw InstallationError("locked")
    }

    private val dir get() = context.noBackupFilesDir
    private fun file(name: String) = File(dir, "installation-v1-" + name.toByteArray().sha().b64())

    private fun key(create: Boolean): SecretKey {
        val alias = "net.meshmapper.app.installation.v1.storage"
        val ks = keyStore()
        if (ks.containsAlias(alias)) return ks.getKey(alias, null) as SecretKey
        // Losing the wrapping key cannot authorize replacement of saved records.
        if (!create || (dir.list() ?: throw IOException()).any { it.startsWith("installation-v1-") }) {
            throw IOException()
        }
        return KeyGenerator.getInstance("AES", KEYSTORE).run {
            init(KeyGenParameterSpec.Builder(alias, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
                .setKeySize(256).setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .setUserAuthenticationRequired(false).build())
            generateKey()
        }
    }

    override fun read(name: String): ByteArray? {
        val file = file(name)
        if (file.confirmedAbsent()) return null
        if (file.length() !in 28L..196636L) throw IOException()
        return openRecord(key(false), name, file.readBytes())
    }

    override fun save(name: String, bytes: ByteArray) {
        val encrypted = sealRecord(key(true), name, bytes)
        val target = file(name)
        val pending = File(dir, target.name + ".tmp")
        FileOutputStream(pending).use {
            it.write(encrypted)
            it.fd.sync()
        }
        Os.rename(pending.path, target.path)
        val directory = Os.open(dir.path, OsConstants.O_RDONLY, 0)
        try { Os.fsync(directory) } finally { Os.close(directory) }
    }
}

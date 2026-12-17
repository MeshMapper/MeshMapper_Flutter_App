package net.meshmapper.app

import android.content.Context
import android.util.Xml
import com.google.crypto.tink.Aead
import com.google.crypto.tink.BinaryKeysetReader
import com.google.crypto.tink.DeterministicAead
import com.google.crypto.tink.KeysetHandle
import com.google.crypto.tink.aead.AeadConfig
import com.google.crypto.tink.daead.DeterministicAeadConfig
import com.google.crypto.tink.integration.android.AndroidKeystoreKmsClient
import com.google.crypto.tink.subtle.Base64
import com.google.crypto.tink.subtle.Hex
import org.xmlpull.v1.XmlPullParser
import java.io.File
import java.io.IOException
import java.nio.ByteBuffer
import java.security.Key
import java.security.KeyStore
import java.security.PrivateKey
import java.security.spec.MGF1ParameterSpec
import javax.crypto.Cipher
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.IvParameterSpec
import javax.crypto.spec.OAEPParameterSpec
import javax.crypto.spec.PSource

internal class RetiredDevKey(
    private val encrypted: () -> String?,
    private val fallback: () -> String?,
    private val remove: () -> Boolean
) {
    fun handle(delete: Boolean): Fields {
        val a = encrypted()
        val b = fallback()
        if (a != null && b != null && a != b) throw IOException()
        val value = a ?: b
        if (!delete) return if (value == null) mapOf("status" to "absent")
            else mapOf("status" to "present", "nonblank" to !value.protocolBlank())
        if (value != null && (!remove() || encrypted() != null || fallback() != null)) throw IOException()
        return mapOf("status" to "committed")
    }
}

private const val STORE = "MeshMapperSecure"
private const val PREFIX = "VGhpcyBpcyB0aGUgcHJlZml4IGZvciBhIHNlY3VyZSBzdG9yYWdlCg_"
private const val ITEM = PREFIX + "developer_server_api_key"
private const val KEYS = "__androidx_security_crypto_encrypted_prefs_key_keyset__"
private const val VALUES = "__androidx_security_crypto_encrypted_prefs_value_keyset__"
private const val RSA = "FlutterSecureSAlgorithmKey"
private const val AES = "FlutterSecureSAlgorithmStorage"

internal interface LegacyPreferences {
    val directory: File
    fun absent(file: File): Boolean
    fun parser(): XmlPullParser
    fun cached(file: String, name: String): String?
    fun master(): Aead
    fun unwrap(oaep: Boolean, wrapped: ByteArray): Key
    fun remove(names: Set<String>): Boolean
}

private class AndroidLegacyPreferences(private val context: Context) : LegacyPreferences {
    override val directory = File(context.dataDir, "shared_prefs")
    override fun absent(file: File) = file.confirmedAbsent()
    override fun parser() = Xml.newPullParser()
    override fun cached(file: String, name: String) =
        context.getSharedPreferences(file, Context.MODE_PRIVATE).getString(name, null)
    override fun master() = AndroidKeystoreKmsClient().getAead("android-keystore://_androidx_security_master_key_")

    override fun remove(names: Set<String>): Boolean {
        val editor = context.getSharedPreferences(STORE, Context.MODE_PRIVATE).edit()
        names.forEach { editor.remove(it) }
        return editor.commit()
    }

    override fun unwrap(oaep: Boolean, wrapped: ByteArray): Key {
        val alias = context.packageName + ".FlutterSecureStoragePluginKey" + if (oaep) "OAEP" else ""
        val key = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }.getKey(alias, null) as PrivateKey
        val rsa = Cipher.getInstance(if (oaep) "RSA/ECB/OAEPPadding" else "RSA/ECB/PKCS1Padding",
            "AndroidKeyStoreBCWorkaround")
        if (oaep) rsa.init(Cipher.UNWRAP_MODE, key,
            OAEPParameterSpec("SHA-256", "MGF1", MGF1ParameterSpec.SHA1, PSource.PSpecified.DEFAULT))
        else rsa.init(Cipher.UNWRAP_MODE, key)
        return rsa.unwrap(wrapped, "AES", Cipher.SECRET_KEY)
    }
}

// A failed SharedPreferences commit still mutates the process cache. Validate
// the file independently before interpreting absence or accepting a deletion.
// Inspect names and the requested strings only. Do not migrate other entries.
private fun disk(prefs: LegacyPreferences, file: String, names: Set<String>): Map<String, String> {
    prefs.cached(file, names.first()) // Wait for Android's backup restoration on first open.
    val xml = File(prefs.directory, "$file.xml")
    if (!prefs.absent(File(xml.path + ".bak"))) throw IOException()
    val found = mutableMapOf<String, String>()
    if (!prefs.absent(xml)) xml.inputStream().use { stream ->
        val parser = prefs.parser()
        parser.setInput(stream, "UTF-8")
        require(parser.nextTag() == XmlPullParser.START_TAG && parser.name == "map")
        var encryptedNames = false
        while (parser.nextTag() == XmlPullParser.START_TAG) {
            require(parser.name == "string")
            val key = requireNotNull(parser.getAttributeValue(null, "name"))
            if (key in names) {
                require(key !in found)
                found[key] = parser.nextText()
            } else {
                if (file == STORE && !key.startsWith(PREFIX) && key !in listOf(KEYS, VALUES, RSA, AES)) {
                    encryptedNames = true
                }
                while (parser.next() != XmlPullParser.END_TAG) require(parser.eventType == XmlPullParser.TEXT)
            }
        }
        require(parser.name == "map")
        while (parser.next() != XmlPullParser.END_DOCUMENT) require(parser.isWhitespace)
        if (encryptedNames && KEYS in names && KEYS !in found) throw IOException()
    }
    for (name in names) {
        if (prefs.cached(file, name) != found[name]) throw IOException()
    }
    return found
}

// Read existing AndroidX encrypted keysets without invoking any create,
// cleartext fallback or automatic migration path in the storage plugin.
internal fun retiredDevKey(context: Context) = retiredDevKey(AndroidLegacyPreferences(context))

internal fun retiredDevKey(prefsFile: LegacyPreferences): RetiredDevKey {
    var encryptedName: String? = null
    val encrypted = {
        val metadata = disk(prefsFile, STORE, setOf(KEYS, VALUES))
        if (metadata.isEmpty()) null else {
            AeadConfig.register()
            DeterministicAeadConfig.register()
            if (metadata.size != 2) throw IOException()
            val master = prefsFile.master()
            fun keyset(name: String) = KeysetHandle.read(
                BinaryKeysetReader.withBytes(Hex.decode(metadata.getValue(name))), master)
            val keys = keyset(KEYS).getPrimitive(DeterministicAead::class.java)
            val values = keyset(VALUES).getPrimitive(Aead::class.java)
            val name = Base64.encode(keys.encryptDeterministically(ITEM.toByteArray(), STORE.toByteArray()))
            encryptedName = name
            disk(prefsFile, STORE, setOf(name))[name]?.let { decodePreference(values, name, it) }
        }
    }
    val fallback = {
        val prefs = disk(prefsFile, STORE, setOf(ITEM, RSA, AES))
        prefs[ITEM]?.let { legacyCiphertext(prefsFile, prefs, it) }
    }
    return RetiredDevKey(encrypted, fallback) {
        prefsFile.remove(setOfNotNull(encryptedName, ITEM))
    }
}

internal fun decodePreference(values: Aead, name: String, stored: String): String {
    val plain = ByteBuffer.wrap(values.decrypt(Base64.decode(stored), name.toByteArray()))
    require(plain.int == 0 && plain.int == plain.remaining())
    return ByteArray(plain.remaining()).also { plain.get(it) }.utf8().also { require(it != "__NULL__") }
}

// flutter_secure_storage 9.x stores the fallback ciphertext under the
// prefixed name. Its ordinary cipher constructors regenerate missing keys,
// so unwrap only the existing key using the saved algorithm identifiers.
private fun legacyCiphertext(prefsFile: LegacyPreferences, prefs: Map<String, String>, stored: String): String {
    val oaep = when (prefs[RSA]) {
        null, "RSA_ECB_PKCS1Padding" -> false
        "RSA_ECB_OAEPwithSHA_256andMGF1Padding" -> true
        else -> throw IOException()
    }
    val gcm = when (prefs[AES]) {
        null, "AES_CBC_PKCS7Padding" -> false
        "AES_GCM_NoPadding" -> true
        else -> throw IOException()
    }
    val name = if (gcm) "VGhpcyBpcyB0aGUga2V5IGZvcihBIHNlY3XyZZBzdG9yYWdlIEFFUyBLZXkK"
        else "VGhpcyBpcyB0aGUga2V5IGZvciBhIHNlY3VyZSBzdG9yYWdlIEFFUyBLZXkK"
    val wrapped = disk(prefsFile, "FlutterSecureKeyStorage", setOf(name)).getValue(name)
    val secret = prefsFile.unwrap(oaep, Base64.decode(wrapped))
    val bytes = Base64.decode(stored)
    val cipher = Cipher.getInstance(if (gcm) "AES/GCM/NoPadding" else "AES/CBC/PKCS7Padding")
    val size = if (gcm) 12 else 16
    if (gcm) cipher.init(Cipher.DECRYPT_MODE, secret, GCMParameterSpec(128, bytes, 0, size))
    else cipher.init(Cipher.DECRYPT_MODE, secret, IvParameterSpec(bytes, 0, size))
    return cipher.doFinal(bytes, size, bytes.size - size).utf8()
}

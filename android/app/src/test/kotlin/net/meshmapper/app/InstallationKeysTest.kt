package net.meshmapper.app

import com.google.crypto.tink.Aead
import com.google.crypto.tink.BinaryKeysetWriter
import com.google.crypto.tink.DeterministicAead
import com.google.crypto.tink.KeyTemplates
import com.google.crypto.tink.KeysetHandle
import com.google.crypto.tink.aead.AeadConfig
import com.google.crypto.tink.daead.DeterministicAeadConfig
import com.google.crypto.tink.subtle.Base64
import com.google.crypto.tink.subtle.EllipticCurves
import com.google.crypto.tink.subtle.Hex
import com.google.gson.Gson
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.IOException
import java.nio.ByteBuffer
import java.security.KeyPair
import java.security.KeyPairGenerator
import java.security.Signature
import java.security.interfaces.ECPublicKey
import java.security.spec.ECGenParameterSpec
import javax.crypto.KeyGenerator
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import org.kxml2.io.KXmlParser

class InstallationKeysTest {
    private val site = mapOf("audience" to "https://dev.meshmapper.net", "environment" to "dev")
    private val provider = "android_key_attestation"
    private fun id(n: Int) = ByteArray(16) { n.toByte() }.b64()
    private val old = "net.meshmapper.app.installation.v1.dev.request." + id(1)
    private val next = old.dropLast(22) + id(2)
    private val local = old.replace("request", "recording")
    private val files = mutableMapOf<String, ByteArray>()
    private val pairs = mutableMapOf<String, KeyPair>()
    private var locked = false
    private var failWrite = false
    private var failAfter = false
    // What the key store reports for a challenged key, and how it can fail.
    private var level = KeyBacking.SECURE
    private var chain = 4
    private var keystoreFailure: Exception? = null
    private var backingFailure: Exception? = null
    private var deleteFailure: Exception? = null
    private var generated = 0
    private val vault = object : InstallationVault {
        override fun checkUnlocked() { if (locked) throw InstallationError("locked") }
        override fun read(name: String) = files[name]
        override fun save(name: String, bytes: ByteArray) {
            if (failWrite) throw IOException()
            files[name] = bytes
            if (failAfter) throw IOException()
        }
    }
    private val backing = object : InstallationKeyStore {
        override fun generate(alias: String, challenge: ByteArray?) {
            if (challenge != null) keystoreFailure?.let { throw it }
            assertFalse(alias in pairs)
            generated++
            pairs[alias] = KeyPairGenerator.getInstance("EC").apply {
                initialize(ECGenParameterSpec("secp256r1"))
            }.generateKeyPair()
        }
        override fun lookup(alias: String) = pairs[alias]?.let {
            KeyInfo(alias, it.public as ECPublicKey)
        }
        override fun backing(alias: String) = backingFailure?.let { throw it } ?: level
        override fun delete(alias: String) {
            deleteFailure?.let { deleteFailure = null; throw it }
            assertNotNull(pairs.remove(alias))
        }
        override fun evidence(alias: String) = List(chain) { byteArrayOf(it.toByte()) }
        override fun sign(alias: String, bytes: ByteArray) =
            Signature.getInstance("SHA256withECDSA").run {
                initSign(pairs.getValue(alias).private)
                update(bytes)
                sign()
            }
    }
    private fun restart() = InstallationKeys(vault, backing) { 100L }
    private var keys = restart()
    private fun create(alias: String, context: Fields? = null, hash: ByteArray? = context?.let { control(it).sha() }): KeyInfo {
        val method = if (alias == local) "createRecordingKey" else "createRequestKey"
        val args = site + ("alias" to alias) + (hash?.let { mapOf("challenge" to it) } ?: emptyMap()) +
            (context?.let { mapOf("challenge_context" to control(it)) } ?: emptyMap())
        val reply = keys.handle(method, args) as Map<*, *>
        val info = backing.lookup(alias)!!
        assertEquals(info.jwk, reply["jwk"])
        if (hash != null) assertEquals(chain, (reply["certificate_chain"] as List<*>).size)
        else assertFalse(reply.containsKey("certificate_chain"))
        return info
    }
    private fun sign(alias: String, purpose: String, bytes: ByteArray) {
        val raw = keys.handle("sign", site + mapOf("alias" to alias, "purpose" to purpose, "bytes" to bytes)) as ByteArray
        assertEquals(64, raw.size)
        assertTrue(Signature.getInstance("SHA256withECDSA").run {
            initVerify(pairs.getValue(alias).public)
            update(bytes)
            verify(EllipticCurves.ecdsaIeee2Der(raw))
        })
    }
    private fun deny(block: () -> Unit) {
        try { block(); fail("accepted") } catch (_: IllegalArgumentException) {}
    }
    @Test fun exchangeJournalCanHoldFullEvidence() {
        val record = state().replace("\"generation\"", "\"journal\":\"" + "A".repeat(131072) + "\",\"generation\"")
        replace(record)
        assertEquals(record, read()["record"])
    }
    private fun read() = keys.handle("readInstallationState", site) as Map<*, *>
    private fun replace(record: String, expected: Any? = read()["record"]) =
        keys.handle("replaceInstallationState", site + mapOf("expected_record" to expected, "record" to record))
    private fun state(alias: String = old, gen: Int = 0, op: Map<String, String>? = null,
                      recovery: Map<String, String>? = null, source: String = provider, request: String? = null,
                      approval: String? = null): String {
        val record = mutableMapOf<String, Any>("provider" to source, "request_key_alias" to alias, "generation" to gen)
        if (gen > 0) record["install_id"] = id(3)
        if (request != null) record["request_id"] = request
        if (approval != null) record["approval_id"] = approval
        if (op != null) record["pending_operation"] = op
        if (op?.get("action") == "rotate") record["proposed_request_key_alias"] = next
        if (recovery != null) record["recovery_operation"] = recovery
        return Gson().toJson(site + mapOf("version" to 1, "installation" to record))
    }
    private fun op(action: String, n: Int) =
        mapOf("action" to action, "environment" to "dev", "platform" to "android", "op_id" to id(n))
    private fun challenge(purpose: String, op: Map<String, String>, gen: Int, source: String = provider) =
        mapOf("protocol" to "mm-app-v1", "purpose" to purpose, "provider" to source,
            "audience" to site.getValue("audience"), "generation" to gen, "expires_at" to 210,
            "operation_hash" to control(op).sha().b64(), "requested_scope" to "mapping",
            "install_id_or_empty" to if (gen > 0) id(3) else "", "nonce" to ByteArray(32).b64(), "challenge_id" to id(4))
    private fun enroll(): KeyInfo {
        val op = op("create", 5)
        val c = challenge("enroll", op, 0)
        replace(state(op = op))
        val k = create(old, c)
        val e = control(c + ("request_key_thumbprint" to k.thumbprint))
        sign(old, "enrollment", e)
        replace(state(gen = 1))
        return k
    }

    @Test fun storageCompareReplaceLockCorruptionLossAndRestore() {
        assertEquals("absent", read()["status"])
        locked = true
        try { read(); fail() } catch (e: InstallationError) { assertEquals("locked", e.code) }
        locked = false
        deny { keys.handle("readInstallationState", site + ("environment" to "live")) }
        deny { replace(state().replace("android_key_attestation", "app_attest")) }
        deny { replace(state().replace("\"version\"", "\"version\":1,\"version\"")) }
        assertEquals(mapOf("status" to "committed"), replace(state()))
        assertEquals(mapOf("status" to "conflict"), replace(state(next), null))
        failWrite = true
        try { replace(state(next)); fail() } catch (_: IOException) {}
        keys = restart()
        assertEquals(state(), read()["record"])
        failWrite = false
        failAfter = true
        try { replace(state(next)); fail() } catch (_: IOException) {}
        failAfter = false
        keys = restart()
        assertEquals(state(next), read()["record"])
        files[files.keys.single()] = byteArrayOf(0)
        deny { replace(state(), null) }
        files.clear()
        assertEquals("absent", read()["status"])
    }

    @Test fun ciphertextIsBoundToTheScopeAndDevice() {
        val key = KeyGenerator.getInstance("AES").generateKey()
        val encrypted = sealRecord(key, "dev", state().toByteArray())
        assertFalse(encrypted.decodeToString().contains(old))
        assertEquals(state(), openRecord(key, "dev", encrypted).decodeToString())
        for ((k, name) in listOf(key to "live", KeyGenerator.getInstance("AES").generateKey() to "dev")) {
            try { openRecord(k, name, encrypted); fail() } catch (_: java.security.GeneralSecurityException) {}
        }
        // An emptied record is still a record, the smallest the vault reads.
        val empty = sealRecord(key, "dev", ByteArray(0))
        assertEquals(28, empty.size)
        assertEquals(0, openRecord(key, "dev", empty).size)
    }

    @Test fun exactChallengeOnlyAndNoAliasRecreationOrSubstitution() {
        val op = op("create", 5)
        val c = challenge("enroll", op, 0)
        replace(state(op = op))
        val digest = control(c).sha()
        val key = create(old, c)
        keys = restart()
        assertEquals(key.thumbprint, create(old, c).thumbprint)
        deny { create(old, c, ByteArray(32)) }
        deny { create(old) }
        deny { create(local, c) }
        deny { create(old.replace(".dev.", ".live.")) }
        val e = c + ("request_key_thumbprint" to key.thumbprint)
        for (bad in listOf(e + ("expires_at" to 100), e + ("nonce" to digest.b64()),
            e + ("operation_hash" to digest.b64()), e + ("requested_scope" to "mapping mapping"))) {
            deny { sign(old, "enrollment", control(bad)) }
        }
        deny { sign(old, "enrollment", byteArrayOf(32) + control(e)) }
        deny { create(next, c) }
        deny { create(next, hash = digest) }
        val other = create(next)
        deny { sign(next, "enrollment", control(c + ("request_key_thumbprint" to other.thumbprint))) }
        pairs[old] = pairs.getValue(next)
        deny { create(old, c) }
        pairs.remove(old)
        deny { create(old, c) }
    }

    private fun refused(code: String, block: () -> Unit) {
        try { block(); fail("accepted") } catch (e: InstallationError) { assertEquals(code, e.code) }
    }

    @Test fun android12NamesASoftwareKeyAndThatIsCannotAttest() {
        val op = op("create", 5)
        val c = challenge("enroll", op, 0)
        replace(state(op = op))
        // Android 12 and later name the level. A key they call software, with
        // no chain that could be sent, is the statement, and the key is removed.
        level = KeyBacking.SOFTWARE
        for (length in listOf(3, 1, 0, 6)) {
            chain = length
            refused("unsupported") { create(old, c) }
            assertTrue(pairs.isEmpty())
        }
        keys = restart()
        refused("unsupported") { create(old, c) }
        assertTrue(pairs.isEmpty())
        // A plain key for an account approval needs no attestation.
        val consent = op("authorize", 10) + ("consent_id" to id(11))
        replace(state(next, op = consent, source = "portal"))
        val plain = create(next)
        sign(next, "enrollment", control(challenge("portal_consent", consent, 0, "portal") +
            ("request_key_thumbprint" to plain.thumbprint)))
    }

    @Test fun oneSoftwareKeyBeforeAndroid12IsOnlyAFailedAttempt() {
        val op = op("create", 5)
        val c = challenge("enroll", op, 0)
        replace(state(op = op))
        // Before Android 12 the key store only says "not inside secure
        // hardware", which may be one hardware error. The first such key fails
        // the attempt and is removed.
        level = KeyBacking.SOFTWARE_UNPROVEN
        chain = 3
        refused("unavailable") { create(old, c) }
        assertTrue(pairs.isEmpty())
        // A later attempt makes a new key. Software again: now it is a statement.
        keys = restart()
        refused("unsupported") { create(old, c) }
        assertTrue(pairs.isEmpty())
        // It stays one while every new key says the same.
        refused("unsupported") { create(old, c) }
        assertTrue(pairs.isEmpty())
    }

    @Test fun aKeyThatCanAttestStartsTheCountAgain() {
        val op = op("create", 5)
        val c = challenge("enroll", op, 0)
        replace(state(op = op))
        level = KeyBacking.SOFTWARE_UNPROVEN
        chain = 3
        refused("unavailable") { create(old, c) }
        // The next key is in secure hardware, though its chain is too short.
        level = KeyBacking.SECURE
        deny { create(old, c) }
        // So one more software key, in a new attempt, is the first again.
        replace(state(next, op = op))
        level = KeyBacking.SOFTWARE_UNPROVEN
        refused("unavailable") { create(next, c) }

        // The same after a key that came with a chain that can be sent.
        files.clear()
        pairs.clear()
        keys = restart()
        replace(state(op = op))
        refused("unavailable") { create(old, c) }
        chain = 4
        val k = create(old, c)
        sign(old, "enrollment", control(c + ("request_key_thumbprint" to k.thumbprint)))
        replace(state(gen = 1))
        val rotate = op("rotate", 12) + ("old_key_thumbprint" to k.thumbprint)
        replace(state(gen = 1, op = rotate))
        chain = 3
        refused("unavailable") { create(next, challenge("rotate", rotate, 1)) }
        refused("unsupported") { create(next, challenge("rotate", rotate, 1)) }
        assertEquals(setOf(old), pairs.keys)
    }

    @Test fun theSameSoftwareKeySeenTwiceIsOneResult() {
        val op = op("create", 5)
        val c = challenge("enroll", op, 0)
        replace(state(op = op))
        level = KeyBacking.SOFTWARE_UNPROVEN
        chain = 0
        // The key cannot be removed this time.
        val broken = IOException()
        deleteFailure = broken
        try { create(old, c); fail("accepted") } catch (e: IOException) {
            assertSame(broken, e)
            assertEquals("unavailable", installationCode(e))
        }
        assertEquals(setOf(old), pairs.keys)
        // The retry finds that key again. It says nothing new.
        keys = restart()
        refused("unavailable") { create(old, c) }
        assertEquals(1, generated)
        assertTrue(pairs.isEmpty())
        refused("unsupported") { create(old, c) }
        assertEquals(2, generated)
        assertTrue(pairs.isEmpty())
    }

    @Test fun aSoftwareReportWithAChainThatCanBeSentVerifiesAsUsual() {
        val op = op("create", 5)
        val c = challenge("enroll", op, 0)
        for (reported in listOf(KeyBacking.SOFTWARE, KeyBacking.SOFTWARE_UNPROVEN)) for (length in 4..5) {
            files.clear()
            pairs.clear()
            keys = restart()
            replace(state(op = op))
            level = reported
            chain = length
            val k = create(old, c)
            assertEquals(k.thumbprint, create(old, c).thumbprint)
            sign(old, "enrollment", control(c + ("request_key_thumbprint" to k.thumbprint)))
            assertEquals(setOf(old), pairs.keys)
        }
    }

    @Test fun onlyAKeyThatNobodyWasShownIsRemoved() {
        val op = op("create", 5)
        val c = challenge("enroll", op, 0)
        replace(state(op = op))
        // A pending key that was handed out stays, whatever is read later.
        val pending = create(old, c)
        chain = 3
        for (reported in listOf(KeyBacking.SOFTWARE, KeyBacking.SOFTWARE_UNPROVEN)) {
            level = reported
            deny { create(old, c) }
            deny { create(old, c) }
        }
        assertEquals(pending.thumbprint, backing.lookup(old)!!.thumbprint)
        // Those reads counted for nothing either.
        replace(state(next, op = op))
        refused("unavailable") { create(next, c) }
        // Neither does the key of an installation or of a recording go.
        level = KeyBacking.SECURE
        chain = 4
        files.clear()
        pairs.clear()
        keys = restart()
        val recording = create(local)
        val k = enroll()
        val open = control(opening(k))
        val rotate = op("rotate", 12) + ("old_key_thumbprint" to k.thumbprint)
        replace(state(gen = 1, op = rotate))
        chain = 3
        level = KeyBacking.SOFTWARE
        refused("unsupported") { create(next, challenge("rotate", rotate, 1)) }
        level = KeyBacking.SOFTWARE_UNPROVEN
        refused("unavailable") { create(next, challenge("rotate", rotate, 1)) }
        refused("unsupported") { create(next, challenge("rotate", rotate, 1)) }
        assertEquals(setOf(local, old), pairs.keys)
        assertEquals(k.thumbprint, backing.lookup(old)!!.thumbprint)
        assertEquals(recording.thumbprint, backing.lookup(local)!!.thumbprint)
        sign(old, "recording_open", open)
    }

    @Test fun aKeyUnderReviewIsNotJudgedAgain() {
        val op = op("create", 5)
        val c = challenge("enroll", op, 0)
        replace(state(op = op))
        // An interrupted removal leaves a software key that nothing confirmed.
        level = KeyBacking.SOFTWARE_UNPROVEN
        chain = 3
        deleteFailure = IOException()
        try { create(old, c); fail("accepted") } catch (_: IOException) {}
        // If the record meanwhile names a request under review, hands off.
        replace(state(op = op, request = id(8)))
        deny { create(old, c) }
        level = KeyBacking.SOFTWARE
        deny { create(old, c) }
        assertEquals(setOf(old), pairs.keys)
    }

    @Test fun bootReportKeepsOnlyKnownValuesAndToleratesMissingProperties() {
        assertEquals(mapOf("boot" to "orange", "locked" to "0"), bootReport {
            when (it) {
                "ro.boot.verifiedbootstate" -> "orange"
                "ro.boot.flash.locked" -> "0"
                else -> error("unexpected property")
            }
        })
        assertEquals(mapOf("boot" to "unknown", "locked" to "unknown"), bootReport {
            if (it == "ro.boot.flash.locked") throw IOException("private")
            "orange.private"
        })
    }

    @Test fun onlyChallengedGenerationMarksAProviderFailure() {
        val provider = java.security.ProviderException("private")
        val failure = AttestationGenerationFailure(provider)
        assertEquals("unavailable", installationCode(failure))
        assertEquals(mapOf("category" to "provider", "generationFailed" to true),
            installationDiagnostics(failure))
        assertEquals(mapOf("category" to "provider"), installationDiagnostics(provider))
    }

    @Test fun nativeDiagnosticsNeverForwardTheExceptionOrItsMessage() {
        val failure = java.security.ProviderException("private", IOException("private"))
        assertEquals(mapOf("category" to "provider"), installationDiagnostics(failure))
        assertEquals(mapOf("category" to "io"), installationDiagnostics(IOException("private")))
        assertNull(installationDiagnostics(IllegalStateException("private")))
    }

    @Test fun keyStoreFailuresAndBadChainsAreNeverCalledUnsupported() {
        val op = op("create", 5)
        val c = challenge("enroll", op, 0)
        replace(state(op = op))
        // A hardware key with a missing, short, long or oversized chain.
        for (length in listOf(0, 1, 3, 6)) {
            chain = length
            deny { create(old, c) }
        }
        chain = 4
        assertEquals("denied", installationCode(IllegalArgumentException()))
        // The key store fails before it can say anything about the key.
        files.clear()
        pairs.clear()
        keys = restart()
        replace(state(op = op))
        for (failure in listOf(java.security.ProviderException(), IOException(),
            java.security.KeyStoreException(), IllegalStateException(), NullPointerException())) {
            keystoreFailure = failure
            try { create(old, c); fail("accepted") } catch (e: Exception) {
                assertSame(failure, e)
                assertEquals("unavailable", installationCode(e))
            }
        }
        keystoreFailure = null
        // Nor can it say where the key lives, and the chain cannot be sent.
        chain = 3
        for (failure in listOf(java.security.ProviderException(), IllegalStateException())) {
            backingFailure = failure
            try { create(old, c); fail("accepted") } catch (e: Exception) {
                assertSame(failure, e)
                assertEquals("unavailable", installationCode(e))
            }
        }
        backingFailure = null
        chain = 4
        create(old, c)
        // Only the explicit statement travels as "unsupported".
        assertEquals("unsupported", installationCode(InstallationError("unsupported")))
        assertEquals("locked", installationCode(InstallationError("locked")))
        assertEquals("missing", installationCode(InstallationError("missing")))
    }

    @Test fun keyBackingFollowsWhatTheKeyStoreReports() {
        // Before Android 12 the key store only says inside secure hardware or
        // not, and "not" alone is no proof about the device.
        assertEquals(KeyBacking.SECURE, keyBacking(null, true))
        assertEquals(KeyBacking.SOFTWARE_UNPROVEN, keyBacking(null, false))
        // From Android 12 it names the level. Only "software" is a statement
        // that no secure hardware holds the key. Unknown is not.
        for (inside in listOf(true, false)) {
            assertEquals(KeyBacking.SOFTWARE,
                keyBacking(android.security.keystore.KeyProperties.SECURITY_LEVEL_SOFTWARE, inside))
        }
        for (level in listOf(android.security.keystore.KeyProperties.SECURITY_LEVEL_TRUSTED_ENVIRONMENT,
            android.security.keystore.KeyProperties.SECURITY_LEVEL_STRONGBOX,
            android.security.keystore.KeyProperties.SECURITY_LEVEL_UNKNOWN_SECURE,
            android.security.keystore.KeyProperties.SECURITY_LEVEL_UNKNOWN, 99)) {
            assertEquals(KeyBacking.SECURE, keyBacking(level, false))
        }
    }

    private fun opening(k: KeyInfo, kind: String = "registered") = site + mapOf(
        "protocol" to "mm-app-v1", "action" to "open", "recording_id" to id(9),
        "started_at" to 99, "public_key" to "A".repeat(64), "ver" to "APP-1.5.0",
        "thumbprint" to k.thumbprint, "kind" to kind, "who" to "a/b <é>", "power_dbm" to "-1")
    private fun final(open: ByteArray) = mapOf("protocol" to "mm-app-v1", "action" to "final",
        "recording_id" to id(9), "opening_hash" to open.sha().b64(),
        "chunks_hash" to ByteArray(32).b64(), "chunk_count" to 1)

    @Test fun rotationRecoveryAndHistoricalCapture() {
        val k = enroll()
        val open = control(opening(k))
        sign(old, "recording_open", open)
        val op = op("rotate", 6) + ("old_key_thumbprint" to k.thumbprint)
        val c = challenge("rotate", op, 1)
        deny { create(next, c) }
        replace(state(gen = 1, op = op))
        val k2 = create(next, c)
        val e = control(c + ("request_key_thumbprint" to k2.thumbprint))
        deny { sign(next, "recording_open", control(opening(k2))) }
        deny { sign(old, "rotation_previous", e) }
        sign(next, "enrollment", e)
        replace(state(gen = 1, op = op))
        deny { sign(old, "rotation_previous", e) }
        sign(next, "enrollment", e)
        sign(old, "rotation_previous", e)
        val recovery = op("recover", 7) + ("original_op_id" to id(6))
        replace(state(gen = 1, op = op, recovery = recovery))
        keys = restart()
        val fresh = challenge("recover", recovery, 2)
        val denied = fresh + ("request_key_thumbprint" to k.thumbprint)
        sign(old, "enrollment", control(denied))
        deny { sign(old, "enrollment", control(denied + ("requested_scope" to "device.report"))) }
        val removed = pairs.remove(old)!!
        val recovered = fresh + ("request_key_thumbprint" to k2.thumbprint)
        sign(next, "enrollment", control(recovered))
        deny { sign(next, "enrollment", control(recovered + ("generation" to 4))) }
        pairs[old] = removed
        replace(state(next, 2))
        keys = restart()
        sign(old, "recording_open", open)
        deny { sign(old, "recording_open", control(opening(k) + ("recording_id" to id(10)))) }
        deny { sign(old, "recording_final", control(final(open) + ("chunk_count" to 8193))) }
        deny { sign(next, "recording_final", control(final(open))) }
        sign(old, "recording_final", control(final(open)))
        sign(next, "recording_open", control(opening(k2) + ("recording_id" to id(10))))
    }

    @Test fun localFirstBindingAndMalformedOpenings() {
        val recording = create(local)
        val localOpening = opening(recording, "local")
        for (field in listOf("kind" to "registered", "who" to "é".repeat(41), "power_dbm" to "-31",
            "radio_freq" to "bad", "public_key" to "ab", "extra" to "x")) {
            deny { sign(local, "recording_open", control(localOpening + field)) }
        }
        val bytes = control(localOpening)
        sign(local, "recording_open", bytes)
        val manifest = control(final(bytes))
        sign(local, "recording_final", manifest)
        val k = enroll()
        val bind = op("bind", 8) + mapOf("recording_id" to id(9), "manifest_hash" to manifest.sha().b64(),
            "recording_key_thumbprint" to recording.thumbprint)
        val e = challenge("first_binding", bind, 1) + ("request_key_thumbprint" to k.thumbprint)
        replace(state(gen = 1, op = bind))
        sign(local, "first_binding", control(e))
        deny { sign(old, "first_binding", control(e)) }
        deny { sign(local, "first_binding", control(e + ("request_key_thumbprint" to recording.thumbprint))) }
    }

    @Test fun currentKeyOnlyForRequestProofAndRegisteredOpen() {
        val k = create(old)
        deny { sign(old, "recording_open", control(opening(k))) }
        val header = Gson().toJson(mapOf("alg" to "ES256", "typ" to "dpop+jwt", "jwk" to k.jwk))
        val empty = byteArrayOf().sha().b64()
        val claims = mapOf("htu" to site["audience"] + "/wardrive-api.php/auth", "htm" to "POST",
            "iat" to 1, "jti" to id(1), "op_id" to id(2), "ath" to empty, "body_hash" to empty, "query_hash" to empty)
        fun proof(h: String = header, c: Map<String, Any> = claims) =
            (h.toByteArray().b64() + "." + Gson().toJson(c).toByteArray().b64()).toByteArray()
        deny { sign(old, "request_proof", proof()) }
        replace(state(gen = 1, source = "portal"))
        sign(old, "request_proof", proof())
        sign(old, "request_proof", proof(c = claims + ("htu" to site["audience"] + "/debug/submitdebug.php/support-ticket")))
        deny { sign(old, "request_proof", proof(c = claims + ("htu" to site["audience"] + "/debug/submitdebug.php/create-ticket"))) }
        for (bad in listOf(header.replace("\"x\"", "\"\\u0078\":0,\"x\""), "\uFEFF$header",
            header.replace(k.jwk.getValue("x"), empty))) {
            deny { sign(old, "request_proof", proof(bad)) }
        }
        for (field in listOf("htm" to "GET", "htu" to site["audience"] + "/wardrive-api.php/status",
            "htu" to site["audience"] + "/debug/submitdebug.php/upload/", "query_hash" to ByteArray(32).b64())) {
            deny { sign(old, "request_proof", proof(c = claims + field)) }
        }
    }

    @get:Rule val temp = TemporaryFolder()

    private class Preferences(override val directory: File) : LegacyPreferences {
        val item = "VGhpcyBpcyB0aGUgcHJlZml4IGZvciBhIHNlY3VyZSBzdG9yYWdlCg_developer_server_api_key"
        val keys = "__androidx_security_crypto_encrypted_prefs_key_keyset__"
        val values = "__androidx_security_crypto_encrypted_prefs_value_keyset__"
        val xml = File(directory, "MeshMapperSecure.xml")
        val backup = File(directory, "MeshMapperSecure.xml.bak")
        val disk = mutableMapOf<String, String>()
        val cache = mutableMapOf<String, String>()
        var fail = false
        var inaccessible = false
        val other = "VGhpcyBpcyB0aGUgcHJlZml4IGZvciBhIHNlY3VyZSBzdG9yYWdlCg_portal_app_token"
        private val aes = KeyGenerator.getInstance("AES").generateKey()
        private val wrapping = KeyGenerator.getInstance("AES").generateKey()
        private val cipher = object : Aead {
            override fun decrypt(input: ByteArray, aad: ByteArray) = openRecord(wrapping, aad.b64(), input)
            override fun encrypt(input: ByteArray, aad: ByteArray) = sealRecord(wrapping, aad.b64(), input)
        }

        override fun master(): Aead {
            if (inaccessible) throw IOException()
            return cipher
        }
        override fun parser() = KXmlParser()
        override fun absent(file: File) = !file.exists()
        override fun cached(file: String, name: String): String? =
            if (file == "MeshMapperSecure") cache[name] else if (name == aesName) "AA==" else null
        override fun unwrap(oaep: Boolean, wrapped: ByteArray): java.security.Key {
            assertTrue(oaep)
            assertArrayEquals(byteArrayOf(0), wrapped)
            return aes
        }

        fun sync() {
            xml.writeText(encode(disk))
            cache.clear()
            cache.putAll(disk)
        }

        override fun remove(names: Set<String>): Boolean {
            cache.keys.removeAll(names)
            if (fail) return false
            disk.keys.removeAll(names)
            sync()
            return true
        }

        private fun encode(entries: Map<String, String>) =
            entries.entries.joinToString("\n", "<map>", "</map>") {
                "<string name=\"" + it.key + "\">" + it.value + "</string>"
            }

        private val aesName = "VGhpcyBpcyB0aGUga2V5IGZvcihBIHNlY3XyZZBzdG9yYWdlIEFFUyBLZXkK"

        fun fallback(plain: String) {
            File(directory, "FlutterSecureKeyStorage.xml").writeText(encode(mapOf(aesName to "AA==")))
            disk["FlutterSecureSAlgorithmKey"] = "RSA_ECB_OAEPwithSHA_256andMGF1Padding"
            disk["FlutterSecureSAlgorithmStorage"] = "AES_GCM_NoPadding"
            val encryption = javax.crypto.Cipher.getInstance("AES/GCM/NoPadding")
            encryption.init(javax.crypto.Cipher.ENCRYPT_MODE, aes)
            disk[item] = Base64.encode(encryption.iv + encryption.doFinal(plain.toByteArray()))
            sync()
        }

        fun encrypted(plain: String): String {
            AeadConfig.register()
            DeterministicAeadConfig.register()
            fun keyset(name: String, template: String): KeysetHandle {
                val handle = KeysetHandle.generateNew(KeyTemplates.get(template))
                val output = ByteArrayOutputStream()
                handle.write(BinaryKeysetWriter.withOutputStream(output), cipher)
                disk[name] = Hex.encode(output.toByteArray())
                return handle
            }
            val names = keyset(keys, "AES256_SIV").getPrimitive(DeterministicAead::class.java)
            val entries = keyset(values, "AES256_GCM").getPrimitive(Aead::class.java)
            val name = Base64.encode(names.encryptDeterministically(item.toByteArray(), "MeshMapperSecure".toByteArray()))
            val bytes = plain.toByteArray()
            val value = ByteBuffer.allocate(8 + bytes.size).putInt(0).putInt(bytes.size).put(bytes).array()
            disk[name] = Base64.encode(entries.encrypt(value, name.toByteArray()))
            sync()
            return name
        }

        fun handle(delete: Boolean = false) = retiredDevKey(this).handle(delete)
        fun unavailable(delete: Boolean = false) {
            try { handle(delete); fail("accepted unresolved storage") } catch (_: IOException) {}
        }
    }

    @Test fun failedDeletionCannotAcknowledgeCachedAbsence() {
        val p = Preferences(temp.newFolder())
        assertEquals("absent", p.handle()["status"])
        p.disk[p.other] = "unrelated"
        p.fallback("legacy")
        assertEquals(true, p.handle()["nonblank"])
        val original = p.xml.readText()
        p.fail = true
        p.unavailable(delete = true)
        assertNull(p.cache[p.item])
        assertNotNull(p.disk[p.item])
        p.unavailable()
        p.unavailable(delete = true)
        assertEquals(original, p.xml.readText())
        p.cache.putAll(p.disk) // A restart loads the intact file.
        assertEquals("present", p.handle()["status"])
        p.fail = false
        assertEquals("committed", p.handle(delete = true)["status"])
        assertEquals("unrelated", p.disk[p.other])
        assertEquals("absent", p.handle()["status"])
        assertEquals("committed", p.handle(delete = true)["status"])
    }

    @Test fun rejectRollbackPartialKeysetsAndDisagreement() {
        val p = Preferences(temp.newFolder())
        p.backup.writeText("<map/>")
        p.unavailable()
        assertTrue(p.backup.delete())
        p.disk["unresolved-encrypted-name"] = "value"
        p.sync()
        p.unavailable()
        p.disk.clear()
        for (key in listOf(p.keys, p.values)) {
            p.disk[key] = "00"
            p.sync()
            p.unavailable()
            p.disk.clear()
        }
        p.sync()
        p.cache[p.item] = "missing-on-disk"
        p.unavailable()
        p.fallback("legacy")
        p.cache[p.item] = "different"
        p.unavailable(delete = true)
    }

    @Test fun encryptedLookupNeverFallsThroughAndDeletionIsScoped() {
        val p = Preferences(temp.newFolder())
        p.disk[p.other] = "untouched"
        val name = p.encrypted(" \uFEFF")
        p.inaccessible = true
        p.unavailable()
        p.inaccessible = false
        assertEquals(false, p.handle()["nonblank"])
        p.cache.remove(name)
        p.unavailable()
        p.fallback("conflict")
        p.unavailable(delete = true)
        p.fallback(" \uFEFF")
        val retained = p.disk - setOf(name, p.item)
        assertEquals("committed", p.handle(delete = true)["status"])
        assertEquals(retained, p.disk)
        assertEquals("absent", p.handle()["status"])
    }

    @Test fun renewAndRecoverAfterRevocationRestore() {
        val k = enroll()
        val previousFiles = files.size
        val refresh = op("refresh", 10)
        replace(state(gen = 1, op = refresh))
        val e = challenge("renew", refresh, 3) + ("request_key_thumbprint" to k.thumbprint)
        sign(old, "enrollment", control(e))
        assertEquals(previousFiles, files.size)
        val recovery = op("recover", 11) + ("original_op_id" to id(10))
        replace(state(gen = 1, op = refresh, recovery = recovery))
        keys = restart()
        val fresh = challenge("recover", recovery, 3) + ("request_key_thumbprint" to k.thumbprint)
        sign(old, "enrollment", control(fresh))
        val info = keys.handle("readRequestKey", site + ("alias" to old)) as Map<*, *>
        assertEquals(setOf("alias", "jwk"), info.keys)
        pairs.remove(old)
        try {
            keys.handle("readRequestKey", site + ("alias" to old))
            fail("missing key")
        } catch (e: InstallationError) {
            assertEquals("missing", e.code)
        }
        assertTrue(pairs.isEmpty())
    }

    @Test fun recoveryWitnessSurvivesASecondAttestationAfterStaleDenial() {
        val k1 = enroll()
        val original = op("rotate", 13) + ("old_key_thumbprint" to k1.thumbprint)
        val oldContext = challenge("rotate", original, 1)
        replace(state(gen = 1, op = original))
        val k2 = create(next, oldContext)
        val e = control(oldContext + ("request_key_thumbprint" to k2.thumbprint))
        sign(next, "enrollment", e)
        sign(old, "rotation_previous", e)

        val retry = op("rotate", 14) + ("old_key_thumbprint" to k1.thumbprint)
        val third = old.dropLast(22) + id(15)
        replace(state(gen = 1, op = retry).replace(next, third))
        val c = challenge("rotate", retry, 2)
        val k3 = create(third, c)
        val fresh = control(c + ("request_key_thumbprint" to k3.thumbprint))
        sign(third, "enrollment", fresh)
        sign(old, "rotation_previous", fresh)
        // A refused retry needs another new challenge, still at generation 2.
        val again = op("rotate", 17) + ("old_key_thumbprint" to k1.thumbprint)
        val fourth = old.dropLast(22) + id(18)
        replace(state(gen = 1, op = again).replace(next, fourth))
        val c4 = challenge("rotate", again, 2)
        val k4 = create(fourth, c4)
        val newProof = control(c4 + ("request_key_thumbprint" to k4.thumbprint))
        sign(fourth, "enrollment", newProof)
        sign(old, "rotation_previous", newProof)
        keys = restart()
        val recover = op("recover", 16) + ("original_op_id" to id(13))
        replace(state(gen = 1, op = original, recovery = recover))
        val check = challenge("recover", recover, 2) + ("request_key_thumbprint" to k2.thumbprint)
        deny { sign(next, "enrollment", control(check + ("generation" to 3))) }
        deny { sign(third, "enrollment", control(check + ("request_key_thumbprint" to k3.thumbprint))) }
        sign(next, "enrollment", control(check))
    }

    @Test fun personalKeyCannotRenewHardwareEvidence() {
        val k = create(old)
        val refresh = op("refresh", 10)
        replace(state(gen = 1, op = refresh))
        deny { sign(old, "enrollment", control(challenge("renew", refresh, 1) +
            ("request_key_thumbprint" to k.thumbprint))) }
    }

    @Test fun personalConsentThenVerifiedRotation() {
        val k = create(old)
        val consent = op("authorize", 10) + ("consent_id" to id(11))
        replace(state(op = consent, source = "portal"))
        sign(old, "enrollment", control(challenge("portal_consent", consent, 0, "portal") +
            ("request_key_thumbprint" to k.thumbprint)))
        val rotate = op("rotate", 12) + ("old_key_thumbprint" to k.thumbprint)
        replace(state(gen = 1, op = rotate, source = "portal"))
        val c = challenge("rotate", rotate, 1)
        val k2 = create(next, c)
        val e = control(c + ("request_key_thumbprint" to k2.thumbprint))
        sign(next, "enrollment", e)
        sign(old, "rotation_previous", e)
        val recovery = op("recover", 13) + ("original_op_id" to id(12))
        replace(state(gen = 1, op = rotate, recovery = recovery, source = "portal"))
        val fresh = challenge("recover", recovery, 2)
        deny { sign(old, "enrollment", control(fresh + ("request_key_thumbprint" to k.thumbprint))) }
        sign(next, "enrollment", control(fresh + ("request_key_thumbprint" to k2.thumbprint)))
    }

    @Test fun decodeOnlyAuthenticatedStringPreference() {
        val data = "legacy".toByteArray()
        val encoded = ByteBuffer.allocate(8 + data.size).putInt(0).putInt(data.size).put(data).array()
        val key = KeyGenerator.getInstance("AES").generateKey()
        val cipher = object : Aead {
            override fun decrypt(input: ByteArray, aad: ByteArray) = openRecord(key, aad.utf8(), input)
            override fun encrypt(input: ByteArray, aad: ByteArray) = sealRecord(key, aad.utf8(), input)
        }
        fun value(bytes: ByteArray) = Base64.encode(cipher.encrypt(bytes, data))
        assertEquals("legacy", decodePreference(cipher, "legacy", value(encoded)))
        deny { decodePreference(cipher, "legacy", value(encoded + 0.toByte())) }
        try { decodePreference(cipher, "other", value(encoded)); fail() }
        catch (_: java.security.GeneralSecurityException) {}
    }

    @Test fun recoverPendingCollectionWithOriginalRequestReference() {
        val k = create(old)
        val collect = op("collect", 10) + ("request_id" to id(12))
        fun pending(recovery: Map<String, String>? = null) =
            state(op = collect, recovery = recovery, source = "portal", request = id(12))
        replace(pending())
        sign(old, "enrollment", control(challenge("collect", collect, 0, "portal") +
            ("request_key_thumbprint" to k.thumbprint)))
        val recovery = op("recover", 13) + mapOf("original_op_id" to id(10), "prior_approval_id" to id(12))
        replace(pending(recovery))
        keys = restart()
        sign(old, "enrollment", control(challenge("recover", recovery, 0, "portal") +
            ("request_key_thumbprint" to k.thumbprint)))
        deny { replace(pending(recovery - "prior_approval_id")) }
    }

    @Test fun freshPersonalConsentAfterAuthenticatedUnsupportedRotation() {
        val k = enroll()
        val consent = op("authorize", 10) + ("consent_id" to id(12))
        replace(state(gen = 1, op = consent))
        sign(old, "enrollment", control(challenge("portal_consent", consent, 2, "portal") +
            ("request_key_thumbprint" to k.thumbprint)))
        val recovery = op("recover", 13) + ("original_op_id" to id(10))
        replace(state(gen = 1, op = consent, recovery = recovery))
        sign(old, "enrollment", control(challenge("recover", recovery, 3, "portal") +
            ("request_key_thumbprint" to k.thumbprint)))
    }

    @Test fun backupRulesKeepRecordingFilesAndOmitBothCredentialStores() {
        val dir = File("src/main/res/xml")
        val parser = javax.xml.parsers.DocumentBuilderFactory.newInstance().newDocumentBuilder()
        val cloud = parser.parse(dir.resolve("data_extraction_rules.xml"))
        val legacy = parser.parse(dir.resolve("backup_rules.xml"))
        for (section in listOf(legacy.documentElement, cloud.getElementsByTagName("cloud-backup").item(0),
            cloud.getElementsByTagName("device-transfer").item(0))) {
            val rules = (section as org.w3c.dom.Element).getElementsByTagName("exclude")
            val excluded = (0 until rules.length).map { rules.item(it) as org.w3c.dom.Element }
            assertEquals(setOf("MeshMapperSecure.xml", "FlutterSecureKeyStorage.xml",
                "MeshMapperSecure.xml.bak", "FlutterSecureKeyStorage.xml.bak"),
                excluded.filter { it.getAttribute("domain") == "sharedpref" }.map { it.getAttribute("path") }.toSet())
            assertFalse(excluded.any { it.getAttribute("domain") in listOf("file", "root") })
        }
    }

    @Test fun restoredRotationBindsRecoveryToOriginalServerGeneration() {
        val k = enroll()
        val rotate = op("rotate", 12) + ("old_key_thumbprint" to k.thumbprint)
        replace(state(gen = 2, op = rotate))
        deny { create(next, challenge("rotate", rotate, 2), ByteArray(32)) }
        deny { create(next, challenge("rotate", rotate, 1)) }
        deny { create(next, challenge("rotate", rotate, 2) + ("expires_at" to 100)) }
        assertFalse(next in pairs)
        replace(state(gen = 1, op = rotate))
        val c = challenge("rotate", rotate, 3)
        val k2 = create(next, c)
        val e = control(c + ("request_key_thumbprint" to k2.thumbprint))
        sign(next, "enrollment", e)
        sign(old, "rotation_previous", e)
        val recovery = op("recover", 13) + ("original_op_id" to id(12))
        replace(state(gen = 1, op = rotate, recovery = recovery))
        keys = restart()
        fun proof(generation: Int, key: KeyInfo) = control(challenge("recover", recovery, generation) +
            ("request_key_thumbprint" to key.thumbprint))
        for (key in listOf(k, k2)) {
            deny { sign(key.alias, "enrollment", proof(2, key)) }
            deny { sign(key.alias, "enrollment", proof(5, key)) }
            sign(key.alias, "enrollment", proof(4, key))
        }
        pairs.remove(old)
        sign(next, "enrollment", proof(4, k2))
    }

    @Test fun restoredPersonalReauthorizationAndRecovery() {
        val k = create(old)
        val reauth = op("reauthorize", 11) + mapOf("consent_id" to id(13), "approval_id" to id(12))
        fun checkpoint(recover: Map<String, String>? = null) = state(gen = 1, source = "portal", op = reauth,
            recovery = recover, approval = id(12))
        replace(checkpoint())
        val c = challenge("portal_reauth", reauth, 3, "portal")
        sign(old, "enrollment", control(c + ("request_key_thumbprint" to k.thumbprint)))
        val recovery = op("recover", 15) + mapOf("original_op_id" to id(11), "prior_approval_id" to id(12))
        replace(checkpoint(recovery))
        keys = restart()
        fun proof(gen: Int) = control(challenge("recover", recovery, gen, "portal") +
            ("request_key_thumbprint" to k.thumbprint))
        sign(old, "enrollment", proof(3))
        for (wrong in listOf(1, 2, 4)) deny { sign(old, "enrollment", proof(wrong)) }
    }

    @Test fun localHistorySurvivesEnrollmentButNewCapturesMustUseCurrentKey() {
        val localKey = create(local)
        val opened = control(opening(localKey, "local"))
        sign(local, "recording_open", opened)
        val k = enroll()
        keys = restart()
        sign(local, "recording_open", opened)
        sign(local, "recording_final", control(final(opened)))
        val newLocal = control(opening(localKey, "local") + ("recording_id" to id(10)))
        deny { sign(local, "recording_open", newLocal) }
        sign(old, "recording_open", control(opening(k) + ("recording_id" to id(10))))
        pairs.remove(old)
        deny { sign(local, "recording_open", newLocal) }
        replace(state(gen = 1, source = "portal"))
        deny { sign(local, "recording_open", newLocal) }
    }
}

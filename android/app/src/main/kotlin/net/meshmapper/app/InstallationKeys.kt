package net.meshmapper.app

import com.google.crypto.tink.subtle.EllipticCurves
import java.security.SecureRandom
import java.security.Signature
import java.security.interfaces.ECPublicKey

internal class InstallationError(val code: String) : Exception()

internal interface InstallationVault {
    fun checkUnlocked()
    fun read(name: String): ByteArray?
    fun save(name: String, bytes: ByteArray)
}

internal interface InstallationKeyStore {
    fun generate(alias: String, challenge: ByteArray?)
    fun lookup(alias: String): KeyInfo?
    /** Where Keystore itself says this key lives. */
    fun backing(alias: String): KeyBacking
    /** Removes a key that no caller was ever shown. */
    fun delete(alias: String)
    fun evidence(alias: String): List<ByteArray>
    fun sign(alias: String, bytes: ByteArray): ByteArray
}

// Android 12 and later name the security level of a key, so SOFTWARE is the
// key store's own statement. Earlier releases only say whether a key is
// inside secure hardware. "Not inside" may also be the answer for one key
// that was made in software after a hardware error, so on its own it proves
// nothing about the device: SOFTWARE_UNPROVEN.
internal enum class KeyBacking { SECURE, SOFTWARE, SOFTWARE_UNPROVEN }

// A chain that the server could take as hardware attestation.
private fun List<ByteArray>.sendable() = size in 4..5 && all { it.size in 1..16384 }

internal class KeyInfo(val alias: String, val publicKey: ECPublicKey) {
    init {
        require(EllipticCurves.isSameEcParameterSpec(publicKey.params, EllipticCurves.getNistP256Params()))
    }

    private val point = EllipticCurves.pointEncode(publicKey.params.curve,
        EllipticCurves.PointFormatType.UNCOMPRESSED, publicKey.w)
    val jwk = mapOf("crv" to "P-256", "kty" to "EC",
        "x" to point.copyOfRange(1, 33).b64(), "y" to point.copyOfRange(33, 65).b64())
    val thumbprint = control(jwk).sha().b64()
}

// One serial owner for every engine. Never send private key material over the channel.
internal class InstallationKeys(
    private val vault: InstallationVault,
    private val store: InstallationKeyStore,
    private val now: () -> Long = { System.currentTimeMillis() / 1000 }
) {
    private val rotations = mutableMapOf<String, String>()

    fun handle(method: String, arguments: Any?): Any {
        val args = arguments.fields()
        val site = InstallationSite(args.text("audience"))
        require(args["environment"] == site.environment)
        vault.checkUnlocked()
        if (method == "readInstallationState" || method == "replaceInstallationState") {
            return state(site, args, method == "replaceInstallationState")
        }
        val alias = args.text("alias")
        val local = site.local(alias)
        val base = "audience environment alias"
        val info: KeyInfo
        when (method) {
            "createRequestKey" -> {
                args.shape(base, "challenge challenge_context")
                require(("challenge" in args) == ("challenge_context" in args))
                require(!local)
                val hash = if ("challenge" in args) args["challenge"] as? ByteArray
                    ?: throw IllegalArgumentException() else null
                if (hash != null) {
                    val bytes = args["challenge_context"] as? ByteArray ?: throw IllegalArgumentException()
                    require(bytes.size in 1..8192 && bytes.sha().contentEquals(hash))
                    val context = parseFields(bytes.utf8())
                    require(context["protocol"] == "mm-app-v1" && bytes.contentEquals(control(context)) &&
                        context["provider"] == ANDROID_PROVIDER)
                    val state = requireNotNull(current(site))
                    val op = site.challenge(context, state, now(), creating = true)
                    when (context["purpose"]) {
                        "enroll" -> require(alias == state["request_key_alias"])
                        "rotate" -> require(alias == state["proposed_request_key_alias"] &&
                            existing(state.text("request_key_alias")).thumbprint == op["old_key_thumbprint"])
                        else -> throw IllegalArgumentException()
                    }
                }
                info = createRequestKey(site.audience, hash, alias)
                if (hash != null) {
                    // "This device cannot attest" was decided in create, before
                    // the key was confirmed. Every other chain is an error here.
                    val chain = store.evidence(alias)
                    require(chain.sendable())
                    return mapOf("alias" to alias, "jwk" to info.jwk, "certificate_chain" to chain)
                }
            }
            "readRequestKey" -> {
                args.shape(base)
                require(!local)
                info = existing(alias, site)
            }
            "createRecordingKey" -> {
                args.shape(base)
                require(local)
                info = create(site, alias, null)
            }
            "sign" -> {
                args.shape("$base bytes purpose")
                val bytes = args["bytes"] as? ByteArray ?: throw IllegalArgumentException()
                require(bytes.size in 1..8192)
                return sign(site, alias, local, bytes, args.text("purpose"))
            }
            else -> throw IllegalArgumentException()
        }
        return mapOf("alias" to alias, "jwk" to info.jwk)
    }

    private fun state(site: InstallationSite, args: Fields, replace: Boolean): Fields {
        val scope = "environment audience"
        args.shape(if (replace) "$scope expected_record record" else scope)
        val name = "state." + site.environment
        val existing = vault.read(name)?.utf8()
        if (existing != null) site.record(existing)
        if (!replace) return if (existing == null) mapOf("status" to "absent")
            else mapOf("status" to "present", "record" to existing)
        if (existing != args["expected_record"]) return mapOf("status" to "conflict")
        val raw = args.text("record")
        site.record(raw)
        rotations.remove(site.environment)
        vault.save(name, raw.toByteArray())
        return mapOf("status" to "committed")
    }

    private fun current(site: InstallationSite) =
        vault.read("state." + site.environment)?.let { site.record(it.utf8()) }

    fun createRequestKey(audience: String, challenge: ByteArray?, alias: String? = null): KeyInfo {
        val site = InstallationSite(audience)
        val name = alias ?: "net.meshmapper.app.installation.v1.${site.environment}.request." +
            ByteArray(16).also { SecureRandom().nextBytes(it) }.b64()
        require(!site.local(name) && (challenge == null || challenge.size == 32))
        return create(site, name, challenge)
    }

    // Reserve the exact creation parameters before touching Keystore. If
    // interrupted between generation and confirmation, resume that key only.
    private fun create(site: InstallationSite, alias: String, hash: ByteArray?): KeyInfo {
        val name = "key.$alias"
        val role = hash?.b64() ?: "plain"
        val saved = vault.read(name)?.utf8()
        if (saved != null) require(saved.substringBefore(':') == role)
        val prior = store.lookup(alias)
        if (saved == null) {
            require(prior == null)
            vault.save(name, role.toByteArray())
        }
        if (prior == null) {
            require(saved == null || saved == role)
            val state = current(site)
            if (state?.get("request_key_alias") == alias) {
                require(state["install_id"] == null && state["approval_id"] == null && state["request_id"] == null)
            }
            store.generate(alias, hash)
        }
        val info = prior ?: requireNotNull(store.lookup(alias))
        // Until the record below confirms a key, no caller has been shown it.
        if (hash != null && (saved == null || saved == role)) judge(site, alias, info)
        val confirmed = "$role:${info.thumbprint}"
        if (saved == null || saved == role) vault.save(name, confirmed.toByteArray())
        else require(saved == confirmed)
        return info
    }

    // The one place that can say "this device cannot attest". It looks at a
    // challenged key once, before anyone else has seen it. The statement needs
    // both: Keystore says the key is in software, and the key came with no
    // chain that could be sent. Such a key is of no use, so it is removed and
    // a retry starts with a new one. A key store that can only say "not inside
    // secure hardware" has to say it for two different keys, made by two
    // calls, with no key in between that could attest: the first time is just
    // a failed attempt. Every failure to read the key or its chain stays an
    // error, and a chain that can be sent is verified as usual whatever
    // Keystore says about the key.
    private fun judge(site: InstallationSite, alias: String, info: KeyInfo) {
        val seen = "software.seen"
        val earlier = vault.read(seen)?.utf8().orEmpty()
        val backing = if (store.evidence(alias).sendable()) KeyBacking.SECURE else store.backing(alias)
        if (backing == KeyBacking.SECURE) {
            if (earlier.isNotEmpty()) vault.save(seen, ByteArray(0))
            return
        }
        // Never the key of an installation or of a request under review.
        val state = current(site)
        if (state?.get("request_key_alias") == alias &&
            (state["install_id"] != null || state["approval_id"] != null || state["request_id"] != null)) return
        val certain = backing == KeyBacking.SOFTWARE || (earlier.isNotEmpty() && earlier != info.thumbprint)
        if (backing == KeyBacking.SOFTWARE_UNPROVEN && earlier != info.thumbprint) {
            vault.save(seen, info.thumbprint.toByteArray())
        }
        store.delete(alias)
        throw InstallationError(if (certain) "unsupported" else "unavailable")
    }

    private fun existing(alias: String, reading: InstallationSite? = null): KeyInfo {
        val info = store.lookup(alias)
        if (info == null && reading != null) {
            val state = current(reading)
            if (state != null && state["request_key_alias"] == alias &&
                ("install_id" in state || "request_id" in state)) throw InstallationError("missing")
        }
        requireNotNull(info)
        require(vault.read("key.$alias")?.utf8()?.substringAfter(':', "") == info.thumbprint)
        return info
    }

    private fun sign(site: InstallationSite, alias: String, local: Boolean, bytes: ByteArray, purpose: String): ByteArray {
        val info = existing(alias)
        var rotation = false
        if (purpose == "request_proof") {
            require(!local && enrolled(site, alias))
            site.proof(bytes, info.jwk)
        } else {
            val value = parseFields(bytes.utf8())
            require(value["protocol"] == "mm-app-v1" && bytes.contentEquals(control(value)))
            when (purpose) {
                "recording_open", "recording_final" -> capture(site, value, purpose, local, info, bytes.sha())
                "first_binding", "enrollment", "rotation_previous" -> {
                    val state = requireNotNull(current(site))
                    val op = site.challenge(value, state, now())
                    if (purpose == "first_binding") {
                        require(local && value["purpose"] == "first_binding" &&
                            op["recording_key_thumbprint"] == info.thumbprint &&
                            enrolled(site, state.text("request_key_alias")) &&
                            existing(state.text("request_key_alias")).thumbprint == value["request_key_thumbprint"])
                        val final = vault.read("final.$alias." + op.text("recording_id"))
                        require(final?.b64() == op["manifest_hash"])
                    } else {
                        require(!local && value["purpose"] != "first_binding")
                        authorize(site, state, value, op, info, purpose, bytes.sha().b64())
                        rotation = purpose == "enrollment" && value["purpose"] == "rotate"
                    }
                }
                else -> throw IllegalArgumentException()
            }
        }
        val der = store.sign(alias, bytes)
        require(Signature.getInstance("SHA256withECDSA").run {
            initVerify(info.publicKey)
            update(bytes)
            verify(der)
        })
        if (rotation) rotations[site.environment] = bytes.sha().b64()
        return EllipticCurves.ecdsaDer2Ieee(der, 64)
    }

    private fun enrolled(site: InstallationSite, alias: String): Boolean {
        val state = current(site) ?: return false
        return state["install_id"] != null && state["request_key_alias"] == alias &&
            (state["provider"] != ANDROID_PROVIDER || challenged(alias))
    }

    private fun challenged(alias: String): Boolean =
        requireNotNull(vault.read("key.$alias")).utf8().substringBefore(':') != "plain"

    private fun bind(name: String, hash: ByteArray) {
        val saved = vault.read(name)
        if (saved == null) vault.save(name, hash) else require(saved.contentEquals(hash))
    }

    private fun capture(site: InstallationSite, value: Fields, purpose: String, local: Boolean,
                        info: KeyInfo, hash: ByteArray) {
        val suffix = info.alias + "." + value.text("recording_id", 16)
        val name = "opening.$suffix"
        val prior = vault.read(name)
        if (purpose == "recording_open") {
            site.opening(value, local, info.thumbprint)
            if (prior == null) {
                if (local) require(current(site)?.get("install_id") == null)
                else require(enrolled(site, info.alias))
            }
            bind(name, hash)
        } else {
            value.shape("protocol action recording_id opening_hash chunks_hash chunk_count")
            require(value["action"] == "final" && prior?.b64() == value.text("opening_hash", 32))
            value.text("chunks_hash", 32)
            value.number("chunk_count", 1, 8192)
            bind("final.$suffix", hash)
        }
    }

    private fun authorize(site: InstallationSite, state: Fields, value: Fields, op: Fields,
                          info: KeyInfo, purpose: String, digest: String) {
        val current = state.text("request_key_alias")
        val rotate = op["action"] == "rotate"
        val proposed = if (rotate) state.text("proposed_request_key_alias") else current
        val recovering = value["purpose"] == "recover"
        val android = value["provider"] == ANDROID_PROVIDER
        val previous = purpose == "rotation_previous"
        if (previous) {
            require(rotate && !recovering && current == info.alias && rotations[site.environment] == digest &&
                existing(proposed).thumbprint == value["request_key_thumbprint"])
        } else {
            require(value["request_key_thumbprint"] == info.thumbprint)
            if (android) require(challenged(info.alias))
            else if ("install_id" !in state || rotate) require(!challenged(info.alias))
            if (rotate && recovering && current == info.alias) {
                // An unsupported rotation can commit a denial under the old K.
                require(android && state["provider"] == ANDROID_PROVIDER && op["old_key_thumbprint"] == info.thumbprint)
            } else {
                require(proposed == info.alias)
                if (rotate) require(op["old_key_thumbprint"] != info.thumbprint)
            }
        }
        if (rotate && !recovering) require(existing(current).thumbprint == op["old_key_thumbprint"])
        if (!previous && !recovering && (rotate || op["action"] == "create")) {
            val role = if (android) control(value - "request_key_thumbprint").sha().b64() else "plain"
            require(vault.read("key.${info.alias}")?.utf8() == "$role:${info.thumbprint}")
        }
        // Keep recovery tied to the originally signed exchange, even if
        // its challenge expired and the old private key is no longer usable.
        val name = "operation.${site.environment}"
        val hash = control(mapOf("operation" to control(op).sha().b64(), "current" to current,
            "proposed" to proposed, "provider" to value["provider"], "scopes" to value["requested_scope"],
            "install" to value["install_id_or_empty"])).sha()
        // A stale unsupported verdict may require new evidence under K1.
        // Retain one previous witness until the replacement is resolved.
        // It is usable only with that exact operation, aliases and generation.
        val id = op.text("op_id")
        val generation = value.number("generation")
        val prefix = "$id:${hash.b64()}:"
        val prior = vault.read(name)?.utf8()?.lines().orEmpty()
        val hardwareRotation = android && rotate && state["provider"] == ANDROID_PROVIDER
        if (recovering) {
            val candidates = if (hardwareRotation) prior else prior.take(1)
            val witness = requireNotNull(candidates.singleOrNull { it.startsWith(prefix) })
            val signed = witness.removePrefix(prefix).toLong()
            // Rotation or consent may advance the server generation once.
            // Reauthentication and renewal keep the signed generation.
            val advance = signed > 0 && op["action"] in listOf("rotate", "authorize", "replace")
            require(generation == signed || (advance && generation == signed + 1))
        } else if (prior.any { it.substringBefore(':') == id }) {
            require(prior.first() == prefix + generation)
        } else {
            // Multiple refused fresh proofs can share a generation. Keep
            // the pre-advance witness through each of those attempts.
            val previous = if (hardwareRotation) prior.firstOrNull {
                it.substringAfterLast(':').toLong() == generation - 1
            } else null
            val retained = previous?.let { "\n$it" }.orEmpty()
            vault.save(name, (prefix + generation + retained).toByteArray())
        }
    }
}

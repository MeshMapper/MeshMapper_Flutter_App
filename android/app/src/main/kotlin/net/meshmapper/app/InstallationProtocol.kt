package net.meshmapper.app

import com.google.gson.Strictness
import com.google.gson.stream.JsonReader
import com.google.gson.stream.JsonToken
import java.io.StringReader
import java.security.MessageDigest
import kotlin.io.encoding.Base64

internal typealias Fields = Map<String, Any?>
internal const val ANDROID_PROVIDER = "android_key_attestation"
private val encoding = Base64.UrlSafe.withPadding(Base64.PaddingOption.ABSENT)
internal fun ByteArray.b64() = encoding.encode(this)
internal fun ByteArray.sha() = MessageDigest.getInstance("SHA-256").digest(this)
internal fun ByteArray.utf8() = decodeToString(throwOnInvalidSequence = true)
private fun decode(s: String) = encoding.decode(s).also { require(it.b64() == s) }
internal fun String.protocolBlank() = all {
    it in '\t'..'\r' || it == '\u0085' || it == '\uFEFF' || Character.isSpaceChar(it)
}

internal fun Fields.text(key: String, bytes: Int? = null): String {
    val s = this[key] as? String ?: throw IllegalArgumentException()
    if (bytes != null) require(decode(s).size == bytes)
    return s
}

internal fun Fields.number(key: String, min: Long = 0, max: Long = 9007199254740991L): Long {
    val n = this[key] as? Long ?: throw IllegalArgumentException()
    require(n in min..max)
    return n
}

internal fun Fields.shape(required: String, optional: String = "") {
    val fields = required.split(' ')
    require(keys.containsAll(fields) && (keys - fields - optional.split(' ')).isEmpty() && "" !in keys)
}

@Suppress("UNCHECKED_CAST")
internal fun Any?.fields(): Fields {
    require(this is Map<*, *> && keys.all { it is String })
    return this as Fields
}

// Objects, strings, null and unsigned integers only. Never collapse duplicate
// decoded member names, coerce numbers, or accept a leading UTF-8 BOM.
internal fun parseFields(text: String): Fields {
    require(!text.startsWith('\uFEFF') && text.encodeToByteArray(throwOnInvalidSequence = true).size <= 65536)
    val input = JsonReader(StringReader(text)).apply { strictness = Strictness.STRICT }
    fun read(depth: Int): Fields {
        require(depth <= 4)
        val fields = mutableMapOf<String, Any?>()
        input.beginObject()
        while (input.hasNext()) {
            val key = input.nextName()
            require(key !in fields)
            fields[key] = when (input.peek()) {
                JsonToken.BEGIN_OBJECT -> read(depth + 1)
                JsonToken.NULL -> { input.nextNull(); null }
                JsonToken.STRING -> input.nextString().also { it.encodeToByteArray(throwOnInvalidSequence = true) }
                JsonToken.NUMBER -> input.nextString().let {
                    require(it.matches(Regex("0|[1-9][0-9]{0,15}")))
                    it.toLong().also { n -> require(n <= 9007199254740991L) }
                }
                else -> throw IllegalArgumentException()
            }
        }
        input.endObject()
        return fields
    }
    try {
        val result = read(0)
        require(input.peek() == JsonToken.END_DOCUMENT)
        return result
    } catch (_: Exception) {
        throw IllegalArgumentException()
    }
}

private fun quoted(value: String) = buildString {
    append('"')
    for (c in value) when (c) {
        '"', '\\' -> append('\\').append(c)
        '\b' -> append("\\b")
        '\t' -> append("\\t")
        '\n' -> append("\\n")
        '\u000c' -> append("\\f")
        '\r' -> append("\\r")
        else -> if (c < ' ') append("\\u" + c.code.toString(16).padStart(4, '0')) else append(c)
    }
    append('"')
}

internal fun control(value: Fields): ByteArray =
    value.toSortedMap().entries.joinToString(",", "{", "}") { (k, v) ->
        quoted(k) + ":" + when (v) {
            is String -> quoted(v)
            is Long, is Int -> v.toString()
            else -> throw IllegalArgumentException()
        }
    }.encodeToByteArray(throwOnInvalidSequence = true)

private val purposes = mapOf(
    "create" to "enroll", "refresh" to "renew", "recover" to "recover", "rotate" to "rotate",
    "authorize" to "portal_consent", "reauthorize" to "portal_reauth", "replace" to "portal_replace",
    "collect" to "collect", "bind" to "first_binding"
)
private val scopes = listOf("mapping", "device.report", "repeater.mine", "repeater.neighbours",
    "repeater.claim", "repeater.unclaim", "debug.upload")
private val paths = listOf("/wardrive-api.php/devices", "/wardrive-api.php/auth",
    "/wardrive-api.php/wardrive", "/wardrive-api.php/repeater",
    "/debug/submitdebug.php/create-ticket", "/debug/submitdebug.php/request-upload",
    "/debug/submitdebug.php/upload/", "/debug/submitdebug.php/upload-complete")

internal class InstallationSite(val audience: String) {
    val environment = when (audience) {
        "https://meshmapper.net" -> "live"
        "https://dev.meshmapper.net" -> "dev"
        else -> throw IllegalArgumentException()
    }

    fun local(alias: String): Boolean {
        val prefix = "net.meshmapper.app.installation.v1.$environment."
        require(alias.startsWith(prefix))
        val parts = alias.substring(prefix.length).split('.')
        require(parts.size == 2 && parts[0] in listOf("request", "recording") && decode(parts[1]).size == 16)
        return parts[0] == "recording"
    }

    private fun operation(op: Fields) {
        require(op["platform"] == "android" && op["environment"] == environment)
        val base = "platform environment action op_id"
        when (op["action"]) {
            "create" -> op.shape(base)
            "refresh" -> op.shape(base, "approval_id")
            "recover" -> op.shape("$base original_op_id", "prior_approval_id")
            "rotate" -> {
                op.shape("$base old_key_thumbprint", "approval_id consent_id")
                require(("approval_id" in op) == ("consent_id" in op))
            }
            "authorize" -> op.shape("$base consent_id")
            "reauthorize" -> {
                op.shape("$base consent_id", "approval_id request_id")
                require(("approval_id" in op) != ("request_id" in op))
            }
            "replace" -> op.shape("$base approval_id consent_id")
            "collect" -> op.shape("$base request_id")
            "bind" -> op.shape("$base recording_id manifest_hash recording_key_thumbprint")
            else -> throw IllegalArgumentException()
        }
        for (name in op.keys - setOf("platform", "environment", "action")) {
            op.text(name, if (name.endsWith("_id")) 16 else 32)
        }
    }

    fun record(raw: String): Fields? {
        val envelope = parseFields(raw)
        envelope.shape("version environment audience installation")
        require(envelope["version"] == 1L && envelope["environment"] == environment && envelope["audience"] == audience)
        if (envelope["installation"] == null) return null
        val state = envelope["installation"].fields()
        state.shape("request_key_alias provider generation",
            "install_id request_id approval_id pending_operation proposed_request_key_alias recovery_operation")
        require(!local(state.text("request_key_alias")) && state["provider"] in listOf(ANDROID_PROVIDER, "portal"))
        require((state.number("generation") > 0) == ("install_id" in state))
        for (name in listOf("install_id", "request_id", "approval_id")) if (name in state) state.text(name, 16)
        val op = if ("pending_operation" in state) state["pending_operation"].fields().also(::operation) else null
        if ("proposed_request_key_alias" in state) {
            val proposed = state.text("proposed_request_key_alias")
            require(!local(proposed) && proposed != state["request_key_alias"] &&
                "install_id" in state && op?.get("action") == "rotate")
        }
        if ("recovery_operation" in state) {
            val recovery = state["recovery_operation"].fields().also(::operation)
            require(op != null && op["action"] != "recover" && recovery["action"] == "recover" &&
                recovery["op_id"] != op["op_id"] && recovery["original_op_id"] == op["op_id"] &&
                recovery["prior_approval_id"] == (op["approval_id"] ?: op["request_id"]) &&
                (op["action"] != "rotate" || "proposed_request_key_alias" in state))
        }
        return state
    }

    fun challenge(value: Fields, state: Fields, now: Long): Fields {
        value.shape("protocol audience purpose provider requested_scope challenge_id nonce expires_at generation " +
            "install_id_or_empty operation_hash request_key_thumbprint")
        require(value["audience"] == audience && value.number("expires_at") > now)
        value.text("challenge_id", 16)
        for (field in listOf("nonce", "operation_hash", "request_key_thumbprint")) value.text(field, 32)
        val wanted = value.text("requested_scope")
        require(wanted.isNotEmpty() && scopes.filter { it in wanted.split(' ') }.joinToString(" ") == wanted)
        val original = state["pending_operation"].fields()
        val op = state["recovery_operation"]?.fields() ?: original
        require(original["action"] != "recover" && value["purpose"] == purposes[op["action"]] &&
            value["operation_hash"] == control(op).sha().b64())
        val installed = "install_id" in state
        require(value["install_id_or_empty"] == (state["install_id"] ?: ""))
        val generation = value.number("generation")
        val saved = state.number("generation")
        require((generation > 0) == installed)
        when {
            // The unsupported verdict can advance the retained K without
            // returning a generation. Explicit consent advances it again.
            installed && original["action"] == "authorize" && state["provider"] == ANDROID_PROVIDER -> {
                val maximum = saved + if (op["action"] == "recover") 2 else 1
                require(generation in saved..maximum)
            }
            original["action"] == "refresh" -> require(generation >= saved)
            op["action"] == "recover" -> require(generation in saved..(saved + 1))
            else -> require(generation == saved)
        }
        val provider = value.text("provider")
        require(provider in listOf("portal", ANDROID_PROVIDER))
        when (original["action"]) {
            "create" -> require(!installed && provider == ANDROID_PROVIDER && state["provider"] == provider)
            "refresh", "rotate" -> {
                require(installed && (provider == "portal") == ("approval_id" in original))
                if (original["action"] == "refresh" || provider == "portal") require(state["provider"] == provider)
            }
            "bind" -> require(installed && provider == state["provider"] && wanted == "mapping" && op === original)
            else -> {
                require(provider == "portal")
                if (original["action"] == "reauthorize") require(("approval_id" in original) == installed)
            }
        }
        if ("request_id" in original) require(original["request_id"] == state["request_id"])
        if ("approval_id" in original) require(original["approval_id"] == (state["approval_id"] ?: state["request_id"]))
        return original
    }

    fun proof(bytes: ByteArray, jwk: Map<String, String>) {
        val parts = bytes.utf8().split('.')
        require(parts.size == 2)
        val header = parseFields(decode(parts[0]).utf8())
        val claims = parseFields(decode(parts[1]).utf8())
        header.shape("typ alg jwk")
        claims.shape("htu htm iat jti ath query_hash body_hash op_id")
        require(header["typ"] == "dpop+jwt" && header["alg"] == "ES256" && header["jwk"] == jwk)
        val target = claims.text("htu")
        require(claims["htm"] == "POST" && paths.any { target == audience + it })
        require((claims.text("query_hash", 32) != byteArrayOf().sha().b64()) == target.endsWith("/upload/"))
        claims.number("iat", 1)
        for (name in listOf("jti", "op_id")) claims.text(name, 16)
        for (name in listOf("ath", "body_hash")) claims.text(name, 32)
    }

    fun opening(value: Fields, local: Boolean, thumbprint: String) {
        value.shape("protocol action kind audience environment recording_id started_at public_key ver thumbprint",
            "who model power power_dbm radio_freq")
        require(value["action"] == "open" && value["audience"] == audience && value["environment"] == environment &&
            value["kind"] == (if (local) "local" else "registered") && value["thumbprint"] == thumbprint)
        value.number("started_at", 1)
        require(value.text("public_key").matches(Regex("[A-F0-9]{64}")))
        require(!value.text("ver").protocolBlank())
        for ((name, limit) in mapOf("ver" to 40, "who" to 80, "model" to 100, "power" to 32)) {
            if (name in value) require(value.text(name).toByteArray().size <= limit)
        }
        if ("radio_freq" in value) require(value.text("radio_freq").matches(Regex("[0-9][0-9.,]{0,39}")))
        if ("power_dbm" in value) {
            if (value["power_dbm"] is String) require((-30..-1).any { it.toString() == value["power_dbm"] })
            else value.number("power_dbm", max = 50)
        }
    }
}

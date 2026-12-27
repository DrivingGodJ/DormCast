package com.dormcast.receiver

import android.net.Uri

data class SavedRoom(
    val id: String,
    val name: String,
    val joinUrl: String,
    val host: String,
    val port: Int,
    val lastUsedAt: Long
)

object RoomStore {
    private val TOKEN_REGEX = Regex("^[a-fA-F0-9]{64}$")

    fun directRoom(name: String, host: String, port: Int): SavedRoom = SavedRoom(
        id = "$host:$port",
        name = name.trim().ifBlank { host },
        joinUrl = "http://$host:$port",
        host = host,
        port = port,
        lastUsedAt = System.currentTimeMillis()
    )

    fun extractToken(joinUrl: String): String? {
        val fragment = runCatching { Uri.parse(joinUrl.trim()).fragment }.getOrNull() ?: return null
        val token = fragment.split('&')
            .mapNotNull { part ->
                val idx = part.indexOf('=')
                if (idx > 0 && part.substring(0, idx) == "join") part.substring(idx + 1) else null
            }
            .firstOrNull() ?: return null
        return token.takeIf { TOKEN_REGEX.matches(it) }
    }

    fun parseJoinUrl(raw: String): SavedRoom? {
        val trimmed = raw.trim()
        if (trimmed.isEmpty() || trimmed.any { it.isWhitespace() }) return null

        val normalized = if (trimmed.contains("://")) {
            trimmed
        } else {
            val authEnd = trimmed.indexOfAny(charArrayOf('/', '?', '#')).let { if (it < 0) trimmed.length else it }
            val authority = trimmed.substring(0, authEnd)
            if (authority.isEmpty()) return null
            if (!authority.startsWith("[")) {
                val colonIdx = authority.indexOf(':')
                if (colonIdx >= 0) {
                    val portPart = authority.substring(colonIdx + 1)
                    val parsedPort = portPart.toIntOrNull() ?: return null
                    if (colonIdx == 0 || parsedPort !in 1..65535) return null
                } else if (!authority.contains('.')) {
                    return null
                }
            }
            "http://$trimmed"
        }

        val uri = runCatching { Uri.parse(normalized) }.getOrNull() ?: return null
        val scheme = uri.scheme?.lowercase() ?: return null
        if (scheme != "http" && scheme != "https") return null
        val host = uri.host?.takeIf { it.isNotBlank() } ?: return null
        val authorityTail = uri.encodedAuthority?.substringAfterLast(']')
        if (uri.port == -1 && authorityTail?.contains(':') == true) return null
        val port = if (uri.port > 0) uri.port else if (scheme == "https") 443 else 80
        if (port !in 1..65535) return null

        val fragment = uri.fragment
        val token = if (!fragment.isNullOrEmpty()) {
            val joinParts = fragment.split('&').mapNotNull { part ->
                val idx = part.indexOf('=')
                if (idx > 0 && part.substring(0, idx) == "join") part.substring(idx + 1) else null
            }
            when {
                joinParts.isNotEmpty() -> {
                    val candidate = joinParts.first()
                    if (!TOKEN_REGEX.matches(candidate)) return null
                    candidate
                }
                fragment.split('&').any { it == "join" || it.startsWith("join=") } -> return null
                else -> null
            }
        } else {
            null
        }

        val cleanUrl = if (token != null) {
            "$scheme://$host:$port/#join=$token"
        } else {
            "$scheme://$host:$port"
        }
        return SavedRoom(
            id = "$host:$port",
            name = host,
            joinUrl = cleanUrl,
            host = host,
            port = port,
            lastUsedAt = System.currentTimeMillis()
        )
    }
}

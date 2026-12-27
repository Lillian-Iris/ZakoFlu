package com.meteor.kikoeruflutter

/** Pure filename helpers used when staging SAF subtitle imports. */
object SubtitleImportNames {
    fun sanitizeName(name: String): String {
        // This is a SAF staging copy, not the library. Preserve raw Unicode
        // and meaningful spaces; Dart applies the platform storage policy.
        val sanitized = name.map { character ->
            if (character == '/' || character == '\u0000') {
                "%%%04x".format(character.code)
            } else {
                character.toString()
            }
        }.joinToString("")
        if (sanitized.isEmpty() || sanitized == "." || sanitized == "..") {
            return "selected_folder~${stableNameSuffix(name)}"
        }
        if (sanitized.toByteArray(Charsets.UTF_8).size <= 240) return sanitized
        val extension = sanitized.substringAfterLast('.', "").take(16)
        val prefix = StringBuilder()
        var bytes = 0
        var index = 0
        while (index < sanitized.length) {
            val codePoint = Character.codePointAt(sanitized, index)
            index += Character.charCount(codePoint)
            val next = String(Character.toChars(codePoint))
            bytes += next.toByteArray(Charsets.UTF_8).size
            if (bytes > 180) break
            prefix.append(next)
        }
        return "$prefix~${stableNameSuffix(name)}${if (extension.isEmpty()) "" else ".$extension"}"
    }

    fun stableNameSuffix(value: String): String = java.security.MessageDigest
        .getInstance("SHA-256").digest(value.toByteArray(Charsets.UTF_8))
        .take(6).joinToString("") { "%02x".format(it) }
}

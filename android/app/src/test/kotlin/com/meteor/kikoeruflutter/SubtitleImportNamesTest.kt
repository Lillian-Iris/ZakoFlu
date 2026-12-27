package com.meteor.kikoeruflutter

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class SubtitleImportNamesTest {
    @Test
    fun sanitizeNameEscapesPathSeparators() {
        assertEquals("a%002fb%0000c", SubtitleImportNames.sanitizeName("a/b\u0000c"))
    }

    @Test
    fun sanitizeNameFallsBackForDotNames() {
        assertTrue(SubtitleImportNames.sanitizeName(".").startsWith("selected_folder~"))
        assertTrue(SubtitleImportNames.sanitizeName("..").startsWith("selected_folder~"))
    }

    @Test
    fun sanitizeNameKeepsUnicodeAndShortNames() {
        assertEquals("字幕 文件.srt", SubtitleImportNames.sanitizeName("字幕 文件.srt"))
    }

    @Test
    fun sanitizeNameTruncatesLongNamesAndPreservesExtension() {
        val longName = "字".repeat(120) + ".srt"
        val sanitized = SubtitleImportNames.sanitizeName(longName)
        assertTrue(sanitized.endsWith(".srt"))
        assertTrue(sanitized.toByteArray(Charsets.UTF_8).size <= 240)
    }

    @Test
    fun stableSuffixIsDeterministic() {
        assertEquals(
            SubtitleImportNames.stableNameSuffix("folder"),
            SubtitleImportNames.stableNameSuffix("folder"),
        )
        assertNotEquals(
            SubtitleImportNames.stableNameSuffix("folder"),
            SubtitleImportNames.stableNameSuffix("other"),
        )
    }
}

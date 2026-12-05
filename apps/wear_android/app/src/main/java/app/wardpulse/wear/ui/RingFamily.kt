package app.wardpulse.wear.ui

/** Source-qualified Plan rings carried by the compatible phone projections. */
internal enum class PlanRingSource(val key: String, val label: String, val colorArgb: Int) {
    GEMINI_APPS("google.gemini-apps.plan", "Gemini Apps", 0xFF4086EF.toInt()),
    ANTIGRAVITY("google.antigravity.plan", "Antigravity", 0xFF9F79D9.toInt()),
}

internal data class PlanRingSelection(val source: PlanRingSource, val windowId: String)

internal fun sourcePlanAllowanceFromRingId(ringId: String): PlanRingSelection? {
    if (!ringId.startsWith("allowance.")) return null
    for (source in PlanRingSource.entries) {
        val prefix = "allowance.${source.key}."
        if (ringId.startsWith(prefix) && ringId.length > prefix.length) {
            return PlanRingSelection(source, ringId.substring(prefix.length))
        }
    }
    return null
}

/**
 * Provider-family stroke colors for watch rings
 * (`docs/product/WATCH_RING_DESIGN.md`).
 */
object RingFamily {
    const val CODEX = 0xFF65D78A.toInt()

    /** The Codex plan's Spark limit — the one limit that leaves the family colour. */
    const val CODEX_SPARK = 0xFF186020.toInt()

    const val CLAUDE = 0xFFE8915A.toInt()

    /** Only the recognized included weekly Fable sub-cap has this accent. */
    const val CLAUDE_FABLE = 0xFFFF603D.toInt()

    /** Cursor, and its external models pool by extension. */
    const val CURSOR = 0xFF67E8D4.toInt()

    /** The Cursor plan's own models — the one pool that leaves the family colour. */
    const val CURSOR_OWN = 0xFF7E93B8.toInt()

    /** Deliberately colourless: an id that names no family should not ship. */
    const val FALLBACK = 0xFF8A968F.toInt()

    /** ARGB for WFF [COMPLICATION.RANGED_VALUE_COLORS] / Compose strokes. */
    fun colorArgb(ringId: String): Int =
        sourcePlanAllowanceFromRingId(ringId)?.source?.colorArgb ?: when {
            ringId == "allowance.claude.claude-seven-day-fable" -> CLAUDE_FABLE
            // Before the family branch, or it would never be reached: the limit
            // name sits inside an `allowance.codex.` id.
            ringId.contains("codex.spark") -> CODEX_SPARK
            ringId.startsWith("allowance.codex") ||
                ringId.contains(".codex.") ||
                ringId.startsWith("allowance.openai") ||
                ringId.contains(".openai.") -> CODEX
            // One family, two names: allowances say `claude`, connection keys `anthropic`.
            ringId.startsWith("allowance.claude") ||
                ringId.contains(".claude.") ||
                ringId.contains(".anthropic.") -> CLAUDE
            // Before the family branch, or it would never be reached: the pool
            // name sits inside an `allowance.cursor.` id.
            ringId.contains("cursor-plan-models") -> CURSOR_OWN
            ringId.startsWith("allowance.cursor") || ringId.contains(".cursor.") -> CURSOR
            else -> FALLBACK
        }
}

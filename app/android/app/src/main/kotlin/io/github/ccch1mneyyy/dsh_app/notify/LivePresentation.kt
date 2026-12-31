package io.github.ccch1mneyyy.dsh_app.notify

import io.github.ccch1mneyyy.dsh_app.i18n.AppStrings

/** The Host's measured work, not a percentage inferred from elapsed time. */
data class LiveTaskProgress(val value: Int, val max: Int, val isTimeline: Boolean, val step: String? = null) {
    val label: String get() = if (isTimeline) "$value%" else "$value/$max"

    companion object {
        fun fromMap(raw: Any?): LiveTaskProgress? {
            val map = raw as? Map<*, *> ?: return null
            fun integer(key: String): Int? = when (val n = map[key]) {
                is Int -> n
                is Long -> n.takeIf { it in 0..Int.MAX_VALUE.toLong() }?.toInt()
                else -> null
            }
            val value = integer("value") ?: return null
            val max = integer("max")?.takeIf { it > 0 } ?: return null
            val isTimeline = when (map["kind"]) {
                "checklist" -> false
                "timeline" -> true
                else -> return null
            }
            if (value !in 0..max || isTimeline && max != 100) return null
            return LiveTaskProgress(value, max, isTimeline, (map["step"] as? String)?.compactLiveLine()?.ifEmpty { null })
        }
    }
}

internal data class LivePresentation(
    val title: String,
    val body: String,
    val shortStatus: String,
    val progress: LiveTaskProgress? = null,
    val indeterminate: Boolean = false,
    val showActions: Boolean = false,
    val pausedBar: Boolean = false,
    val shortCriticalText: String = shortStatus,
) {
    val hasBar: Boolean get() = progress != null || indeterminate || pausedBar

    companion object {
        fun of(
            c: LiveContent, locked: Boolean, workingLabel: String,
            processing: String? = null, progressLine: String? = null,
            showLockedTitle: Boolean = false, unlockHint: String? = null,
        ): LivePresentation {
            val working = c.kind == LiveContent.Kind.RUNNING && c.mood == "working"
            val short = if (working) workingLabel else c.chipWords ?: AppStrings.APP_NAME
            val status = if (working) workingLabel else c.chip ?: short
            if (c.kind == LiveContent.Kind.PHONE) {
                return if (locked) LivePresentation(AppStrings.APP_NAME, c.publicText.ifEmpty { short }, short)
                else LivePresentation(short, c.text.ifEmpty { c.title }, short,
                    indeterminate = !c.phonePaused, showActions = true)
            }

            val measured = c.taskProgress.takeUnless { c.ending }
            val progressText = measured?.let { progressLine ?: it.label }
            val percent = c.compactPercent(locked)
            // Android's collapsed Live Update has one short text slot beside
            // the app icon. Keep the percentage first so it sits immediately
            // to the icon; retain the short state when both fit. HyperOS's
            // protocol-3 template splits the same values into left (icon + %)
            // and right (state) areas separately.
            val critical = if (percent == null) short
                else if (percent.length + short.length < 7) "$percent$short" else percent
            val waiting = c.kind == LiveContent.Kind.WAITING
            val title = if (!locked || showLockedTitle) c.title.compactLiveLine().ifEmpty { AppStrings.APP_NAME }
                else AppStrings.APP_NAME
            val statusLine = listOfNotNull(if (locked) unlockHint ?: status else status, progressText).joinToString(" · ")
            val body = when (c.kind) {
                LiveContent.Kind.RUNNING -> if (locked) statusLine else
                    listOfNotNull(listOfNotNull(status, measured?.step).joinToString(" · "), progressText).joinToString("\n")
                LiveContent.Kind.WAITING -> if (locked) statusLine else
                    processing ?: listOfNotNull(statusLine, c.text.takeUnless { it.isBlank() || it == status }).joinToString("\n")
                else -> (if (locked) c.publicText else c.text).ifEmpty { status }
            }
            return LivePresentation(
                title = title,
                body = body,
                shortStatus = short,
                shortCriticalText = critical,
                progress = measured.takeIf { waiting },
                indeterminate = c.kind == LiveContent.Kind.RUNNING,
                showActions = !locked && !c.ending,
                pausedBar = waiting,
            )
        }
    }
}

private val liveWhitespace = Regex("[\\s\\p{Z}\\p{Cc}\\u202a-\\u202e\\u2066-\\u2069]+")

private fun String.compactLiveLine(): String {
    val line = replace(liveWhitespace, " ").trim()
    // The expanded native template may wrap; reserve room for a separate progress line.
    var units = 0
    var offset = 0
    var ellipsisAt = 0
    while (offset < line.length) {
        val point = line.codePointAt(offset)
        units += if (point < 256) 1 else 2
        if (units > 34) return line.substring(0, ellipsisAt).trimEnd() + "…"
        offset += Character.charCount(point)
        if (units <= 32) ellipsisAt = offset
    }
    return line
}

package io.github.ccch1mneyyy.dsh_app.notify

/** Live-thread only. Keep the identity even while another activity takes the card. */
internal class LiveResultDismissal(private val promoteForMs: Long) {
    private var id: String? = null
    private var dismissed = false
    private var promoteUntil = 0L

    fun offer(resultId: String, now: Long, mayPromote: Boolean): Boolean {
        if (id != resultId) {
            if (!mayPromote) return false
            id = resultId
            dismissed = false
            promoteUntil = now + promoteForMs
        }
        return !dismissed
    }

    fun dismiss(resultId: String): Boolean {
        if (id != resultId || dismissed) return false
        dismissed = true
        return true
    }

    fun promotionLeftMs(resultId: String, now: Long): Long =
        if (id == resultId && !dismissed) (promoteUntil - now).coerceAtLeast(0) else 0L
}

package io.github.ccch1mneyyy.dsh_app.notify

import org.junit.Assert.*
import org.junit.Test

class LiveResultDismissalTest {
    @Test fun sameResultStaysDismissedWhileAnotherActivityIsShown() {
        val result = LiveResultDismissal(15_000L)
        assertTrue(result.offer("a", 100, mayPromote = true))
        assertTrue(result.dismiss("a"))
        assertFalse(result.offer("a", 900, mayPromote = true))
        assertEquals(0L, result.promotionLeftMs("a", 900))
    }

    @Test fun oldClickOrDeleteCannotDismissNewResultOrExtendItsPromotion() {
        val result = LiveResultDismissal(15_000L)
        assertTrue(result.offer("a", 100, mayPromote = true))
        assertTrue(result.offer("b", 200, mayPromote = true))
        assertFalse(result.dismiss("a"))
        assertTrue(result.offer("b", 700, mayPromote = true))
        assertEquals(14_500L, result.promotionLeftMs("b", 700))
        assertEquals(0L, result.promotionLeftMs("b", 15_200))
        assertTrue(result.offer("b", 15_200, mayPromote = false)) // Demoted, not dismissed.
        assertFalse(result.offer("never offered", 15_201, mayPromote = false))
    }
}

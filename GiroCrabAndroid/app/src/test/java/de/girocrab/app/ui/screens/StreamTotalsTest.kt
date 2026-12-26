package de.girocrab.app.ui.screens

import de.girocrab.app.model.Booking
import de.girocrab.app.model.FlowTotals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test
import java.time.LocalDate

class StreamTotalsTest {
    private val transfer = listOf(5000L, -5000L).mapIndexed { index, amount ->
        Booking(
            id = "b$index", accountId = "a$index", bookingDate = LocalDate.of(2026, 1, 1),
            amountCents = amount, counterparty = "Eigenkonto", purpose = "Umbuchung",
        )
    }

    @Test fun ownVaultNeverSubstitutesRawSums() {
        assertNull(streamTotals(transfer, demo = false, core = null))
        val zero = FlowTotals(0L, 0L)
        assertEquals(zero, streamTotals(transfer, demo = false, core = zero))
    }

    @Test fun demoUsesLocalAmounts() {
        assertEquals(FlowTotals(5000L, 5000L), streamTotals(transfer, demo = true, core = null))
    }
}

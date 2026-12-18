package net.meshmapper.app

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class TransmissionDeadlineTest {
    @Test fun queuedUsbWriteRechecksAfterSleep() {
        assertTrue(transmissionPermitted(null, 300000))
        assertTrue(transmissionPermitted(300000, 299999))
        assertFalse(transmissionPermitted(300000, 300000))
    }
}

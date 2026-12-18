package net.meshmapper.app

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class TransmissionDeadlineTest {
    @Test fun queuedUsbWriteRechecksAfterSleep() {
        assertTrue(transmissionPermitted(null, 300000))
        assertTrue(transmissionPermitted(300000, 299999))
        assertFalse(transmissionPermitted(300000, 300000))
    }

    @Test fun guaranteedRefusalHasItsOwnStatus() {
        assertNull(usbPreflightError(300000, 299999, true))
        assertEquals("usb_write_not_submitted", usbPreflightError(300000, 300000, true))
        assertEquals("usb_write_not_submitted", usbPreflightError(null, 1, false))
    }
}

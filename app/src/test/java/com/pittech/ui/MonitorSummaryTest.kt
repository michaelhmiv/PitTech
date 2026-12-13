package com.pittech.ui

import com.pittech.devices.signalState
import com.pittech.devices.monitorHeadline

import org.junit.Assert.assertEquals
import org.junit.Test

class MonitorSummaryTest {
    @Test fun freshnessTransitions() {
        for (interval in listOf(15000L, 30000L, 60000L, 120000L, 300000L)) {
            fun state(age: Long?) = signalState(age, interval, "Connected", true)
            assertEquals("Waiting", state(null))
            assertEquals("Live", state(interval * 3))
            assertEquals("Delayed", state(interval * 3 + 1))
            assertEquals("Stale", state(interval * 6 + 1))
            assertEquals("Stale", state(-1))
        }
    }

    @Test fun transportAndModeOverrideFreshReadings() {
        assertEquals("Disconnected", signalState(1, 60000, "Reconnecting…", true))
        assertEquals("Sign in again", signalState(1, 60000, "Sign in again", false))
        assertEquals("Paused", signalState(1, 60000, "Connected", false))
        assertEquals("On demand", signalState(1, 0, "Connected", true))
        assertEquals("Waiting", signalState(1, 60000, null, true))
        assertEquals("2 of 3 updating · Stale", monitorHeadline(listOf("Live", "Live", "Stale")))
        assertEquals("Manual · Connect device", monitorHeadline(emptyList()))
    }
}

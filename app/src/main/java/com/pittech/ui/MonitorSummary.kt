package com.pittech.ui

import androidx.compose.foundation.layout.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.testTag
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.pittech.CooksViewModel
import com.pittech.data.*
import com.pittech.devices.*

internal fun signalState(age: Long?, interval: Long, transport: String?, enabled: Boolean): String = when {
    transport == "Sign in again" -> "Sign in again"
    !enabled -> "Paused"
    interval == 0L -> "On demand"
    transport == "Reconnecting…" || transport == "Disconnected" -> "Disconnected"
    transport == "Unavailable or stale" -> "Unavailable"
    transport == "Connecting…" -> "Connecting"
    transport?.startsWith("Connected") != true || age == null -> "Waiting"
    age < 0 || age > interval * 6 -> "Stale"
    age > interval * 3 -> "Delayed"
    else -> "Live"
}

internal fun readingAge(age: Long): String = when {
    age < 0 -> "Check clock"
    age < 60_000 -> "${age / 1000}s ago"
    age < 3600_000 -> "${age / 60_000}m ago"
    else -> "${age / 3600_000}h ago"
}

internal fun monitorHeadline(states: List<String>): String {
    val live = states.count { it == "Live" }
    return when {
        states.isEmpty() -> "Manual · Connect device"
        states.distinct().size == 1 -> states.first()
        else -> "$live of ${states.size} updating · " + states.filter { it != "Live" }.distinct().joinToString(" / ")
    }
}

@Composable
internal fun MonitorSummary(data: CookDetailData, model: CooksViewModel, now: Long, open: () -> Unit) {
    if (data.cook.status == CookStatus.COMPLETED) return
    val runtime = model.telemetry
    val profiles by runtime.store.profiles.collectAsStateWithLifecycle()
    val messages by runtime.states.collectAsStateWithLifecycle()
    val grill by model.grillState.collectAsStateWithLifecycle()
    val running by model.recordingServiceRunning.collectAsStateWithLifecycle()
    val active = data.cook.status == CookStatus.ACTIVE
    val latest = remember(data.readings) {
        data.readings.filter { it.sourceDeviceId != null && it.samplingIntervalMillis > 0 }
            .groupBy { it.probeId }.mapValues { it.value.maxBy { row -> row.measuredAtUtcMillis } }
    }
    val names = mutableListOf<String>()
    val signals = mutableListOf<Pair<String, String>>()
    fun add(key: String, label: String, interval: Long, state: String?, enabled: Boolean) {
        val row = latest[key]
        val age = row?.let { now - it.measuredAtUtcMillis }
        val status = signalState(age, interval, if (row != null && row.qualityStatus != "valid" && state == "Connected") "Unavailable or stale" else state, active && enabled)
        signals.add((label + (age?.let { " · " + readingAge(it) } ?: "")) to status)
    }
    profiles.filter { it.cookId == data.cook.id }.forEach { profile ->
        profile.sources.filter { it.deviceId in profile.selectedDeviceIds }.forEach { source ->
            names.add(source.label)
            val prefix = profile.id + ":" + source.deviceId
            val state = messages[prefix]
            source.channels.filter { it.kind != TelemetryKind.SETPOINT }.forEach { channel ->
                val key = runtime.probeKey(data.cook.id, source, channel.id)
                val channelState = if (state?.startsWith("Connected") == true) messages[prefix + ":" + channel.id] else state
                add(key, channel.name, if (profile.onLogOnly) 0 else profile.intervalMillis, channelState, profile.monitoring)
            }
        }
    }
    data.recording?.takeUnless { it.status == CookRecordingEntity.STOPPED }?.let { rec ->
        val matches = grill.selectedDeviceId?.let(CookTelemetryPolicy::deviceKey) == rec.controllerKey
        names.add(if (matches) grill.selectedDevice?.name ?: "Grill" else "Grill")
        val state = when {
            !grill.authenticated -> "Sign in again"
            !matches || grill.readingRequestFailed || grill.onlineStatus?.let { it != 0 } == true -> "Disconnected"
            !running || rec.lastReceivedAtUtcMillis == null -> "Waiting"
            else -> "Connected"
        }
        data.probes.filter { it.deviceId == rec.deviceId && it.name != "Setpoint" &&
            (it.name == "Chamber" || it.assignedDishId != null || latest[it.id]?.qualityStatus == "valid") }.forEach {
            add(it.id, it.name, if (rec.samplingMode == "on_log") 0 else rec.samplingIntervalMillis,
                state, rec.status == CookRecordingEntity.RECORDING)
        }
    }
    OutlinedButton(onClick = open, modifier = Modifier.fillMaxWidth().testTag("monitor-summary")) {
        Column {
            Text(monitorHeadline(signals.map { it.second }))
            if (names.isNotEmpty()) Text(names.joinToString(" · "), style = MaterialTheme.typography.labelMedium)
            signals.forEach { (name, status) ->
                Text(name + " · " + status, style = MaterialTheme.typography.bodySmall)
            }
        }
    }
}

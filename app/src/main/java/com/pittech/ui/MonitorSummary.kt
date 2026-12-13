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

@Composable
internal fun MonitorSummary(data: CookDetailData, model: CooksViewModel, now: Long, unit: String, open: () -> Unit) {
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
        val row = if (interval == 0L) null else latest[key]
        val age = row?.let { now - it.measuredAtUtcMillis }
        val status = signalState(age, interval, if (row != null && row.qualityStatus != "valid" && state == "Connected") "Unavailable or stale" else state, active && enabled)
        val value = row?.takeIf { it.qualityStatus == "valid" }?.let {
            val temp = CookTelemetryPolicy.convert(it.value, it.unit, unit)
            " · " + java.lang.String.format(java.util.Locale.getDefault(), "%.0f", temp) + "°" + unit.removePrefix("°")
        }.orEmpty()
        signals.add((label + value + (age?.let { " · " + readingAge(it) } ?: "")) to status)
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
            grill.phase == PolarisPhase.RESTORING || grill.phase == PolarisPhase.DISCOVERING -> "Connecting…"
            !grill.authenticated -> "Sign in again"
            !matches || grill.readingRequestFailed || grill.onlineStatus?.let { it != 0 } == true -> "Disconnected"
            !running || rec.lastReceivedAtUtcMillis == null || rec.lastReceivedAtUtcMillis < rec.resumedAtUtcMillis -> "Waiting"
            rec.gapStartedAtUtcMillis != null -> "Unavailable or stale"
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
    if (active && signals.any { it.second in setOf("On demand", "Stale", "Delayed", "Disconnected", "Unavailable") }) {
        TextButton({ model.readGrillNow(data.cook.id) }, Modifier.testTag("monitor-retry")) {
            Text("Read now")
        }
    }
}

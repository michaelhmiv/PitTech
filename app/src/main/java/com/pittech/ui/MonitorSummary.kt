package com.pittech.ui

import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.ui.unit.dp
import com.pittech.BuildConfig
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.testTag
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.pittech.CooksViewModel
import com.pittech.data.*
import com.pittech.devices.*

@Composable
internal fun MonitorSummary(data: CookDetailData, model: CooksViewModel, now: Long, unit: String, choose: (String) -> Unit, open: () -> Unit) {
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
    var details by remember { mutableStateOf(false) }
    val busy by model.busy.collectAsStateWithLifecycle()
    val foodRows = mutableListOf<Pair<String, String>>()
    val chamberRows = mutableListOf<String>()
    val diagnostics = mutableListOf<String>()
    val signals = mutableListOf<Pair<String, String>>()
    fun add(key: String, label: String, interval: Long, state: String?, enabled: Boolean) {
        val row = if (interval == 0L) data.readings.filter { it.probeId == key }.maxByOrNull { it.measuredAtUtcMillis } else latest[key]
        val age = row?.let { now - it.measuredAtUtcMillis }
        val status = signalState(age, interval, if (row != null && row.qualityStatus != "valid" && state == "Connected") "Unavailable or stale" else state, active && enabled)
        val value = row?.takeIf { it.qualityStatus == "valid" }?.let {
            val temp = CookTelemetryPolicy.convert(it.value, it.unit, unit)
            " · " + java.lang.String.format(java.util.Locale.getDefault(), "%.0f", temp) + "°" + unit.removePrefix("°")
        }.orEmpty()
        val summary = label + value + (age?.let { " · " + readingAge(it) } ?: " · No reading")
        val probe = data.probes.firstOrNull { it.id == key && it.measurementType == "food_probe" }
        if (probe != null) {
            val owner = foodChoices(data.dishes).firstOrNull { it.first == probe.assignedDishId }?.second
            foodRows.add(key to (label + value + " · " + (owner ?: "Assign") + " · " +
                (if (status == "Live") readingAge(age ?: 0L) else status)))
        }
        if (probe == null) chamberRows.add(summary + if (status == "Live") "" else " · " + status)
        diagnostics.add(summary + " · " + status + (row?.let { "\nSaved " + readingAge(now - it.recordedAtUtcMillis) } ?: ""))
        signals.add(summary to status)
    }
    profiles.filter { it.cookId == data.cook.id }.forEach { profile ->
        profile.sources.filter { it.deviceId in profile.selectedDeviceIds }.forEach { source ->
            names.add(source.label)
            diagnostics.add(source.label + if (!profile.monitoring) " · Paused" else if (profile.onLogOnly) " · On demand" else if (profile.background) " · Background requested" else " · While open")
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
        diagnostics.add(if (!grill.authenticated) "Sign in again" else if (!matches) "Choose the original grill" else grill.onlineLabel(now))
        diagnostics.add("Background recording · " + when {
            rec.status != CookRecordingEntity.RECORDING -> "Paused"
            rec.samplingMode == "on_log" -> "On demand"
            running -> "Running"
            else -> "Not running"
        })
        if (matches) {
            diagnostics.add("Successful requests · ${grill.successfulRequests}   Failed · ${grill.failedRequests}")
            grill.lastApiSuccessMillis?.let { diagnostics.add("Last response · " + readingAge(now - it)) }
        }
        diagnostics.add(rec.message)
        data.probes.filter { it.deviceId == rec.deviceId && it.name != "Setpoint" }.forEach {
            add(it.id, it.name, if (rec.samplingMode == "on_log") 0 else rec.samplingIntervalMillis,
                state, rec.status == CookRecordingEntity.RECORDING)
        }
    }
    val rec = data.recording?.takeUnless { it.status == CookRecordingEntity.STOPPED }
    val controller = grill.selectedDevice?.takeIf { BuildConfig.CONTROLLER_TESTING_ENABLED && grill.authenticated && grill.sessionSaved }
    val attached = names.isNotEmpty()
    val live = signals.any { it.second == "Live" }
    val title = when {
        !attached -> "Manual · Connect device"
        live -> "Live · Recording"
        signals.isEmpty() -> "Waiting for channels"
        else -> monitorHeadline(signals.map { it.second })
    }
    Row(Modifier.fillMaxWidth(), verticalAlignment = androidx.compose.ui.Alignment.CenterVertically) {
        OutlinedButton({ if (attached) details = true else open() }, Modifier.weight(1f).testTag("monitor-summary")) {
            Column {
                if (attached) Text(names.distinct().joinToString(" · "), style = MaterialTheme.typography.labelMedium)
                Text(title)
                chamberRows.forEach { Text(it, style = MaterialTheme.typography.bodySmall) }
            }
        }
        if (active && attached && (rec?.status == CookRecordingEntity.RECORDING || profiles.any { it.cookId == data.cook.id && it.monitoring })) {
            TextButton({ model.readGrillNow(data.cook.id) }, Modifier.testTag("monitor-retry"), enabled = !busy) { Text("Refresh") }
        }
    }
    if (active && !attached) {
        if (controller != null && grill.lockedDeviceId == null) {
            Button({ model.attachGrill(data.cook.id, unit) }, Modifier.fillMaxWidth(), enabled = !busy) { Text("Record with " + controller.name) }
        }
        profiles.filter { it.selectedDeviceIds.isEmpty() || it.cookId == null || it.cookId == data.cook.id }.forEach { profile ->
            profile.sources.forEach { source ->
                Button({ model.useSource(data.cook.id, profile.id, source.deviceId) }, Modifier.fillMaxWidth(), enabled = !busy) { Text("Record with " + source.label) }
            }
        }
    }
    if (active && rec != null && rec.status != CookRecordingEntity.RECORDING) {
        TextButton({ if (controller == null) open() else model.resumeGrillRecording(data.cook.id) }, enabled = !busy) {
            Text(if (controller == null) "Reconnect grill" else "Resume recording")
        }
    }
    if (active) foodRows.forEach { (key, label) ->
        TextButton({ choose(key) }, Modifier.fillMaxWidth().testTag("live-probe-$key")) { Text(label) }
    }
    if (details) SheetSurface(onDismiss = { details = false }, title = "Connection details", actions = {
        TextButton({ details = false; open() }) { Text("Manage devices") }
        TextButton({ details = false }) { Text("Done") }
    }) {
        Column(Modifier.verticalScroll(rememberScrollState()), verticalArrangement = Arrangement.spacedBy(10.dp)) {
            Text(names.joinToString(" · "), style = MaterialTheme.typography.titleMedium)
            diagnostics.forEach { Text(it) }
            if (!live) Text("No current automatic readings. Check power and connectivity or reconnect in Manage devices.")
            if (active && signals.any { it.second != "Paused" }) TextButton({ model.readGrillNow(data.cook.id) }, enabled = !busy) { Text("Refresh readings") }
        }
    }
}

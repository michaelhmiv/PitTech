package com.pittech

import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import android.os.PowerManager
import androidx.core.app.NotificationCompat
import androidx.core.app.ServiceCompat
import androidx.core.content.ContextCompat
import com.pittech.data.CookRecordingEntity
import com.pittech.devices.CookTelemetryPolicy
import com.pittech.devices.PolarisPhase
import com.pittech.devices.GrillSamplingMode
import com.pittech.devices.GrillSamplingPolicy
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.flow.distinctUntilChangedBy
import kotlinx.coroutines.launch
import kotlinx.coroutines.isActive

/** Explicit active-cook observation, never a grill-control service. Debug/Dev manifests only. */
class CookRecordingService : Service() {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    private val app get() = application as PitTechApplication
    private var wakeLock: PowerManager.WakeLock? = null
    private var observing = false
    private var telemetryObserving = false

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        getSystemService(NotificationManager::class.java).createNotificationChannel(
            NotificationChannel(CHANNEL, "Cook recording", NotificationManager.IMPORTANCE_LOW),
        )
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == ACTION_PAUSE_TELEMETRY) {
            app.telemetryRuntime.pauseBackground()
            if (observing && app.recordingServiceRunning.value) return START_STICKY
            stopSelf()
            return START_NOT_STICKY
        }
        if (intent?.action == ACTION_TELEMETRY) return monitorTelemetry()
        if (intent == null && BuildConfig.TELEMETRY_BETA_ENABLED &&
            app.telemetryRuntime.store.profiles.value.any { it.monitoring && it.background && !it.onLogOnly }) {
            val result = monitorTelemetry()
            if (BuildConfig.CONTROLLER_TESTING_ENABLED && result == START_STICKY) {
                scope.launch { CookRecordingRecovery.reconcile(this@CookRecordingService) }
            }
            return result
        }
        if (!BuildConfig.CONTROLLER_TESTING_ENABLED) { stopSelf(); return START_NOT_STICKY }
        try {
            ServiceCompat.startForeground(this, NOTIFICATION_ID, notification("Opening cook recording…"),
                if (Build.VERSION.SDK_INT >= 34) ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE else 0)
        } catch (_: Exception) {
            scope.launch { app.database.recordingDao().getActiveRecording()?.let { CookRecordingRecovery.pauseWithNotice(this@CookRecordingService, it.cookId, "Android could not start recording. Open PitTech to resume.") }; stopSelf() }
            return START_NOT_STICKY
        }
        if (intent?.action == ACTION_PAUSE) {
            scope.launch { app.database.recordingDao().getActiveRecording()?.let { app.recordingRepository.pause(it.cookId) }; if (!telemetryObserving) stopSelf() }
            return if (telemetryObserving) START_STICKY else START_NOT_STICKY
        }
        app.recordingServiceRunning.value = true
        CookRecordingRecovery.clearNotice(this)
        if (!observing) {
            observing = true
            scope.launch {
                app.database.recordingDao().observeActiveRecording().distinctUntilChangedBy { it?.let { value -> listOf(value.cookId, value.deviceId, value.resumedAtUtcMillis.toString(), value.samplingMode, value.samplingIntervalMillis.toString()) } }.collectLatest { recording ->
                    if (recording == null) {
                        app.loggingRecordingActive = false
                        app.recordingServiceRunning.value = false
                        if (!telemetryObserving || !app.telemetryRuntime.backgroundSessions.first()) stopSelf()
                        return@collectLatest
                    }
                    app.recordingServiceRunning.value = true
                    val sampling = GrillSamplingPolicy.stored(recording.samplingMode, recording.samplingIntervalMillis)
                    app.grillMonitor.configureSampling(sampling)
                    if (sampling.mode == GrillSamplingMode.ON_LOG) {
                        app.loggingRecordingActive = true
                        app.grillMonitor.setRecording(true)
                        app.recordingServiceRunning.value = false
                        if (!telemetryObserving || !app.telemetryRuntime.backgroundSessions.first()) stopSelf()
                        return@collectLatest
                    }
                    app.loggingRecordingActive = false
                    app.grillMonitor.setRecording(true)
                    coroutineScope {
                    launch {
                        while (true) {
                            renewWakeLease()
                            val current = app.database.recordingDao().getRecording(recording.cookId)
                            if (current?.status != CookRecordingEntity.RECORDING) return@launch
                            val last = current.lastReceivedAtUtcMillis ?: current.resumedAtUtcMillis
                            if (System.currentTimeMillis() - last > GrillSamplingPolicy.receiptWindow(current.samplingIntervalMillis)) app.recordingRepository.markGap(recording.cookId, "Waiting for cloud readings. Missing periods are not filled in.")
                            app.alertRepository.reconcile(this@CookRecordingService, recording.cookId)
                            app.reminderRepository.reconcile(this@CookRecordingService, recording.cookId)
                            val values = app.database.cookDao().observeSensorReadings(recording.cookId).first()
                                .filter { it.sourceDeviceId == current.deviceId && it.measurementType != "setpoint" }
                                .groupBy { it.probeId }.values.joinToString { rows ->
                                    val row = rows.maxBy { it.measuredAtUtcMillis }
                                    val age = System.currentTimeMillis() - row.measuredAtUtcMillis
                                    val health = com.pittech.devices.signalState(age, current.samplingIntervalMillis,
                                        if (current.gapStartedAtUtcMillis != null || row.qualityStatus != "valid") "Unavailable or stale" else "Connected", true)
                                    if (health == "Live") "${row.probeName} ${row.value.toInt()} ${row.unit}"
                                    else "${row.probeName} · $health"
                                }
                            val age = (System.currentTimeMillis() - last).coerceAtLeast(0) / 60_000
                            val plan = app.companionRepository.plan(recording.cookId)
                            val next = plan?.book?.steps?.firstOrNull { (plan.progress[it.id]?.status ?: "pending") == "pending" }?.title
                            getSystemService(NotificationManager::class.java).notify(NOTIFICATION_ID, notification("$values · last receipt ${age}m ago\n${next?.let { "Next: $it · " }.orEmpty()}${sampling.label} · ${current.message}"))
                            delay(30_000L)
                        }
                    }
                    app.grillMonitor.state.collect { state ->
                        if (state.phase == PolarisPhase.RESTORING || state.phase == PolarisPhase.DISCOVERING) return@collect
                        if (!state.authenticated) {
                            CookRecordingRecovery.pauseWithNotice(this@CookRecordingService, recording.cookId, if (state.provider == com.pittech.devices.GrillProvider.PIT_BOSS) "Connect your controller in Devices, then resume recording." else "Sign in to " + state.provider.label + " in Devices, then resume recording.")
                            return@collect
                        }
                        val device = state.devices.firstOrNull { CookTelemetryPolicy.deviceKey(it.id) == recording.controllerKey }
                        if (device == null) {
                            if (state.devices.isNotEmpty() || state.phase == PolarisPhase.READY) CookRecordingRecovery.pauseWithNotice(this@CookRecordingService, recording.cookId, "The attached grill was not found. Check the selected provider in Devices.")
                            return@collect
                        }
                        app.grillMonitor.lockDevice(device.id)
                        if (state.selectedDeviceId != device.id) { app.grillMonitor.selectDevice(device.id); return@collect }
                        app.alertRepository.reportControllerStatus(recording.cookId, state.onlineStatus, state.statusFetchedAtMillis)
                        if (state.readingRequestFailed || state.onlineStatus?.let { it != 0 } == true) app.recordingRepository.markGap(recording.cookId, "Grill offline or cloud readings unavailable.")
                        state.latest?.let {
                            app.recordingRepository.ingest(recording.cookId, recording.controllerKey, it, state)
                            // Durable proof for the live APK upgrade fixture. Android instrumentation
                            // replaces the target process, so verify background receipt before starting it.
                            if (BuildConfig.DEBUG && java.io.File(filesDir, "upgrade-recording-fixture.enabled").exists()) {
                                app.database.recordingDao().getRecording(recording.cookId)?.lastReceivedAtUtcMillis?.let { received ->
                                    java.io.File(filesDir, "upgrade-recording-receipt.txt").writeText(received.toString())
                                }
                            }
                        }
                    }
                    }
                }
            }.invokeOnCompletion { error ->
                if (error != null && error !is CancellationException) {
                    scope.launch {
                        try { app.database.recordingDao().getActiveRecording()?.let { CookRecordingRecovery.pauseWithNotice(this@CookRecordingService, it.cookId, "Recording interrupted. Open PitTech to resume.") } }
                        finally { stopSelf() }
                    }
                }
            }
        }
        return START_STICKY
    }

    private fun monitorTelemetry(): Int {
        if (!BuildConfig.TELEMETRY_BETA_ENABLED) { stopSelf(); return START_NOT_STICKY }
        try {
            ServiceCompat.startForeground(this, NOTIFICATION_ID, telemetryNotification(),
                if (Build.VERSION.SDK_INT >= 34) ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE else 0)
        } catch (_: Exception) {
            app.telemetryRuntime.pauseBackground(); stopSelf(); return START_NOT_STICKY
        }
        app.telemetryRuntime.serviceHosted.value = true
        if (!telemetryObserving) {
            telemetryObserving = true
            scope.launch {
                coroutineScope {
                    launch { while (kotlinx.coroutines.currentCoroutineContext().isActive) { renewWakeLease(); delay(60_000L) } }
                    launch {
                        while (kotlinx.coroutines.currentCoroutineContext().isActive) {
                            delay(30_000L)
                            if (app.database.recordingDao().getActiveRecording() != null) continue
                            val runtime = app.telemetryRuntime
                            val lines = mutableListOf<String>()
                            for (profile in runtime.store.profiles.value) {
                                val cook = profile.cookId ?: continue
                                if (!profile.background || !profile.monitoring || profile.onLogOnly ||
                                    app.database.cookDao().getCook(cook)?.status != com.pittech.data.CookStatus.ACTIVE) continue
                                val rows = app.database.cookDao().observeSensorReadings(cook).first()
                                    .filter { it.samplingIntervalMillis > 0 }.groupBy { it.probeId }
                                for (source in profile.sources.filter { it.deviceId in profile.selectedDeviceIds }) {
                                    val key = profile.id + ":" + source.deviceId
                                    val state = runtime.states.value[key]
                                    for (channel in source.channels.filter { it.kind != com.pittech.devices.TelemetryKind.SETPOINT }) {
                                        val row = rows[runtime.probeKey(cook, source, channel.id)]?.maxByOrNull { it.measuredAtUtcMillis }
                                        val age = row?.let { System.currentTimeMillis() - it.measuredAtUtcMillis }
                                        val status = com.pittech.devices.signalState(age, profile.intervalMillis,
                                            if (state?.startsWith("Connected") == true) runtime.states.value[key + ":" + channel.id] else state, true)
                                        val value = if (status == "Live" && row != null && age != null)
                                            "${row.value.toInt()} ${row.unit} · ${com.pittech.devices.readingAge(age)}" else status
                                        lines.add("${source.label} · ${channel.name} · $value")
                                    }
                                }
                            }
                            if (lines.isNotEmpty()) getSystemService(NotificationManager::class.java)
                                .notify(NOTIFICATION_ID, telemetryNotification(lines.joinToString("\n")))
                        }
                    }
                    app.telemetryRuntime.backgroundSessions.collect { requested ->
                        if (!requested) {
                            val current = app.database.recordingDao().getActiveRecording()
                            if (current == null || current.samplingMode == GrillSamplingMode.ON_LOG.key) stopSelf()
                        }
                    }
                }
            }
        }
        return START_STICKY
    }
    private fun telemetryNotification(summary: String = "Waiting for temperatures · Tap to view your cook") = NotificationCompat.Builder(this, CHANNEL)
        .setSmallIcon(R.drawable.ic_stat_pittech).setContentTitle("PitTech · monitoring temperatures")
        .setContentText(summary).setStyle(NotificationCompat.BigTextStyle().bigText(summary))
        .setOngoing(true).setOnlyAlertOnce(true)
        .setContentIntent(PendingIntent.getActivity(this, 9501, Intent(this, MainActivity::class.java), PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE))
        .addAction(0, "Pause monitoring", PendingIntent.getService(this, 9503,
            Intent(this, CookRecordingService::class.java).setAction(ACTION_PAUSE_TELEMETRY), PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE)).build()

    private fun renewWakeLease() {
        val lease = wakeLock ?: getSystemService(PowerManager::class.java)
            .newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "$packageName:cook-recording").apply { setReferenceCounted(false); wakeLock = this }
        // A timeout releases the lease even if cleanup is interrupted. Renewal happens only
        // during an explicit active cook, and onDestroy always releases it.
        lease.acquire(120_000L)
    }

    private fun notification(message: String) = NotificationCompat.Builder(this, CHANNEL)
        .setSmallIcon(R.drawable.ic_stat_pittech)
        .setContentTitle("PitTech · recording your cook")
        .setContentText(message)
        .setStyle(NotificationCompat.BigTextStyle().bigText(message))
        .setOngoing(true).setOnlyAlertOnce(true)
        .setContentIntent(PendingIntent.getActivity(this, 9501, Intent(this, MainActivity::class.java), PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE))
        .addAction(0, "Pause recording", PendingIntent.getService(this, 9502, Intent(this, CookRecordingService::class.java).setAction(ACTION_PAUSE), PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE))
        .build()

    override fun onDestroy() {
        app.telemetryRuntime.serviceHosted.value = false
        scope.cancel()
        if (!app.loggingRecordingActive) app.grillMonitor.setRecording(false)
        app.recordingServiceRunning.value = false
        wakeLock?.let { if (it.isHeld) it.release() }
        ServiceCompat.stopForeground(this, ServiceCompat.STOP_FOREGROUND_REMOVE)
        super.onDestroy()
    }

    companion object {
        internal const val CHANNEL = "pittech-cook-recording"
        private const val NOTIFICATION_ID = 9501
        private const val ACTION_TELEMETRY = "com.pittech.MONITOR_TELEMETRY"
        private const val ACTION_PAUSE_TELEMETRY = "com.pittech.PAUSE_TELEMETRY"
        internal fun startTelemetry(context: Context) {
            require(BuildConfig.TELEMETRY_BETA_ENABLED)
            ContextCompat.startForegroundService(context, Intent(context, CookRecordingService::class.java).setAction(ACTION_TELEMETRY))
        }
        private const val ACTION_PAUSE = "com.pittech.PAUSE_RECORDING"
        internal fun start(context: Context) {
            require(BuildConfig.CONTROLLER_TESTING_ENABLED) { "Controller recording is available in the test build." }
            ContextCompat.startForegroundService(context, Intent(context, CookRecordingService::class.java))
        }
    }
}

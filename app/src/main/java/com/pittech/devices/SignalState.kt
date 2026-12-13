package com.pittech.devices

internal fun signalState(age: Long?, interval: Long, transport: String?, enabled: Boolean): String = when {
    transport == "Sign in again" -> "Sign in again"
    transport == "Check settings" -> "Check settings"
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

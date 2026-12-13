package com.pittech.ui

import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.testTag

@Composable
internal fun ControllerEntry() {
    var open by remember { mutableStateOf(false) }
    OutlinedButton({ open = true }, Modifier.fillMaxWidth().testTag("controller-open")) {
        Text("Wi-Fi grill or Bluetooth diagnostics")
    }
    if (open) FullScreenSurface(onDismiss = { open = false }, title = "Grill controller", actions = {
        TextButton(onClick = { open = false }, modifier = Modifier.testTag("controller-close")) { Text("Done") }
    }) {
        ControllerDevicesScreen()
    }
}

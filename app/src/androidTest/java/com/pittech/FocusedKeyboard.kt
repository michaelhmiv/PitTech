package com.pittech

import android.app.Activity
import android.os.Build
import android.view.inspector.WindowInspector
import androidx.core.view.ViewCompat
import androidx.core.view.WindowInsetsCompat
import androidx.test.espresso.Espresso.onView
import androidx.test.espresso.Root
import androidx.test.espresso.action.ViewActions.closeSoftKeyboard
import androidx.test.espresso.matcher.ViewMatchers.isRoot
import androidx.test.platform.app.InstrumentationRegistry
import org.hamcrest.Description
import org.hamcrest.TypeSafeMatcher
import java.util.concurrent.TimeUnit

/** Editors and completion choices can own a dialog window above the Activity. */
internal fun closeFocusedSoftKeyboard() {
    onView(isRoot())
        .inRoot(object : TypeSafeMatcher<Root>() {
            override fun describeTo(description: Description) {
                description.appendText("a window with focus")
            }
            override fun matchesSafely(root: Root) = root.decorView.hasWindowFocus()
        })
        .perform(closeSoftKeyboard())
}

/**
 * [closeFocusedSoftKeyboard] only *requests* the hide: on a slow emulator
 * the IME is still animating out for a long while afterwards, and a back
 * press injected in that window is routed to the IME instead of the app —
 * the app never sees it. That is exactly how
 * CookNoteScreenTest.photoFirstCancel… lost its sheet-dismiss back press
 * (issue #316: the composer stayed open past the 15 s wait on both API 36
 * lanes, including on a freshly restarted emulator).
 *
 * ModalBottomSheet / Dialog editors own a separate window above the Activity,
 * so checking only `activity.window.decorView` misses an IME attached to the
 * sheet's dialog window and returns immediately while the keyboard is still
 * open. Poll every active window via [WindowInspector.getGlobalWindowViews]
 * (API 29+) so a following back press deterministically reaches the sheet.
 */
internal fun waitForSoftKeyboardHidden(activity: Activity, timeoutMillis: Long = 15_000) {
    val deadline = System.nanoTime() + TimeUnit.MILLISECONDS.toNanos(timeoutMillis)
    while (true) {
        var hidden = false
        InstrumentationRegistry.getInstrumentation().runOnMainSync {
            val roots = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                WindowInspector.getGlobalWindowViews().ifEmpty { listOf(activity.window.decorView) }
            } else {
                listOf(activity.window.decorView)
            }
            hidden = roots.none { root ->
                val insets = ViewCompat.getRootWindowInsets(root)
                insets != null && insets.isVisible(WindowInsetsCompat.Type.ime())
            }
        }
        if (hidden) return
        if (System.nanoTime() >= deadline) {
            throw AssertionError("The soft keyboard was still visible after ${timeoutMillis} ms; a back press now would be routed to the IME instead of the app.")
        }
        Thread.sleep(50)
    }
}

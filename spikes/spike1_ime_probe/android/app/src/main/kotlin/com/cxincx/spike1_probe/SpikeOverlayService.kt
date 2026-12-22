package com.cxincx.spike1_probe

import android.accessibilityservice.AccessibilityService
import android.util.Log
import android.view.accessibility.AccessibilityEvent

// Debug-only SPIKE-1 probe accessibility service: holds the enabled-service
// condition for TYPE_ACCESSIBILITY_OVERLAY additions and keeps the process alive.
class SpikeOverlayService : AccessibilityService() {
    override fun onServiceConnected() {
        super.onServiceConnected()
        instance = this
        Log.i(SpikeOverlayController.TAG, "SERVICE connected")
    }

    override fun onAccessibilityEvent(event: AccessibilityEvent?) {}

    override fun onInterrupt() {}

    override fun onUnbind(intent: android.content.Intent?): Boolean {
        Log.i(SpikeOverlayController.TAG, "SERVICE unbind")
        return super.onUnbind(intent)
    }

    override fun onDestroy() {
        Log.i(SpikeOverlayController.TAG, "SERVICE destroy")
        if (instance === this) instance = null
        super.onDestroy()
    }

    companion object {
        @Volatile
        var instance: SpikeOverlayService? = null
    }
}

package com.cxincx.spike1_probe

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.util.Log

// Debug-only adb command entry: SHOW/HIDE/DUMP.
class SpikeCommandReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        when (intent.action) {
            "com.cxincx.spike1_probe.SHOW" -> {
                Log.i(SpikeOverlayController.TAG, "CMD SHOW from receiver")
                SpikeOverlayController.show(
                    context,
                    minimalClipboard = intent.getBooleanExtra("clipboard", false),
                    adjustResize = intent.getBooleanExtra("resize", false),
                )
            }
            "com.cxincx.spike1_probe.HIDE" -> {
                Log.i(SpikeOverlayController.TAG, "CMD HIDE from receiver")
                SpikeOverlayController.hide()
            }
            "com.cxincx.spike1_probe.DUMP" -> {
                Log.i(SpikeOverlayController.TAG, "CMD DUMP from receiver status=${SpikeOverlayController.status()}")
                SpikeOverlayController.dumpNow()
            }
            "com.cxincx.spike1_probe.INSET" -> {
                val px = intent.getIntExtra("px", 0)
                SpikeOverlayController.setHostInset(px)
            }
            "com.cxincx.spike1_probe.CMD" -> {
                val cmd = intent.getStringExtra("cmd") ?: ""
                SpikeOverlayController.dartCommand(cmd)
            }
            "com.cxincx.spike1_probe.SET_TEXT" -> {
                val text = intent.getStringExtra("text") ?: ""
                SpikeOverlayController.setText(text)
            }
            else -> Log.i(SpikeOverlayController.TAG, "CMD unknown action=${intent.action}")
        }
    }
}

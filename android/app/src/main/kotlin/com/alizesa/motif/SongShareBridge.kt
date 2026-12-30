package com.alizesa.motif

import android.app.Activity
import android.content.Intent
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/** Text-only Android sharing; desktop uses Flutter's clipboard. */
class SongShareBridge(private val activity: Activity, messenger: BinaryMessenger) {
    private companion object {
        const val REQUEST_SHARE = 58124
    }

    private val channel = MethodChannel(messenger, "motif/song_share")
    private var pending: MethodChannel.Result? = null

    init {
        channel.setMethodCallHandler { call, result ->
            if (call.method == "share") share(call, result) else result.notImplemented()
        }
    }

    @Suppress("DEPRECATION")
    private fun share(call: MethodCall, result: MethodChannel.Result) {
        val text = call.argument<String>("text")
        if (text.isNullOrBlank()) {
            result.error("invalid_share", "Share text is required", null)
            return
        }
        if (pending != null) {
            result.error("share_busy", "A share chooser is already open", null)
            return
        }
        val intent = Intent(Intent.ACTION_SEND).apply {
            type = "text/plain"
            putExtra(Intent.EXTRA_TEXT, text)
            putExtra(Intent.EXTRA_SUBJECT, call.argument<String>("subject"))
        }
        pending = result
        try {
            activity.startActivityForResult(
                Intent.createChooser(intent, call.argument<String>("title")),
                REQUEST_SHARE,
            )
        } catch (error: Exception) {
            pending = null
            result.error("share_failed", error.message, null)
        }
    }

    fun onActivityResult(requestCode: Int): Boolean {
        if (requestCode != REQUEST_SHARE) return false
        // Selection and cancellation both finish silently. Keep Flutter's
        // share button busy until the chooser returns.
        val result = pending
        pending = null
        result?.success(null)
        return true
    }

    fun close() {
        channel.setMethodCallHandler(null)
        val result = pending
        pending = null
        result?.error("share_unavailable", "Share activity detached", null)
    }
}

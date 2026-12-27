package com.alizesa.motif

import android.content.Context
import android.os.Build
import android.os.PowerManager
import com.alizesa.motif.downloads.SafDownloadBridge
import com.alizesa.motif.library.SafLibraryScanner
import com.alizesa.motif.lx.LxFixtureBridge
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.MethodChannel

// The mpv foreground service keeps the process alive. Keep the lock and the
// channels needed to resolve the next song with its Dart engine, too.
class PlaybackPlugin : FlutterPlugin {
    private lateinit var channel: MethodChannel
    private lateinit var lock: PowerManager.WakeLock
    private lateinit var library: SafLibraryScanner
    lateinit var lx: LxFixtureBridge
        private set
    lateinit var downloads: SafDownloadBridge
        private set
    val active get() = lock.isHeld

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        val context = binding.applicationContext
        val messenger = binding.binaryMessenger
        library = SafLibraryScanner(context, messenger)
        lx = LxFixtureBridge(context, messenger)
        downloads = SafDownloadBridge(context, messenger)
        lock = (context.getSystemService(Context.POWER_SERVICE) as PowerManager).newWakeLock(
            PowerManager.PARTIAL_WAKE_LOCK, "Motif:Playback",
        ).apply { setReferenceCounted(false) }
        channel = MethodChannel(messenger, "motif/playback")
        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "sdkInt" -> result.success(Build.VERSION.SDK_INT)
                "setActive" -> {
                    val requested = call.arguments == true
                    if (requested != active) {
                        if (requested) lock.acquire() else lock.release()
                    }
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel.setMethodCallHandler(null)
        if (active) lock.release()
        library.close()
        lx.close()
        downloads.close()
    }
}

package com.alizesa.motif

import android.content.Intent
import android.content.res.Configuration
import android.os.PowerManager
import com.alizesa.motif.lyrics.DesktopLyricBridge
import com.alizesa.motif.library.SafLibraryScanner
import com.alizesa.motif.lx.LxFixtureBridge
import com.alizesa.motif.downloads.SafDownloadBridge
import com.alizesa.motif.network.SourceTrustPlugin
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private var libraryScanner: SafLibraryScanner? = null
    private var lxFixture: LxFixtureBridge? = null
    private var desktopLyrics: DesktopLyricBridge? = null
    private var downloads: SafDownloadBridge? = null
    private var playbackChannel: MethodChannel? = null
    private val playbackLock by lazy {
        (getSystemService(POWER_SERVICE) as PowerManager).newWakeLock(
            PowerManager.PARTIAL_WAKE_LOCK, "Motif:Playback",
        ).apply { setReferenceCounted(false) }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val messenger = flutterEngine.dartExecutor.binaryMessenger
        playbackChannel = MethodChannel(messenger, "motif/playback").apply {
            setMethodCallHandler { call, result ->
                if (call.method == "setActive") {
                    setPlaybackActive(call.arguments == true)
                    result.success(null)
                } else {
                    result.notImplemented()
                }
            }
        }
        desktopLyrics?.close()
        desktopLyrics = DesktopLyricBridge(this, messenger)
        if (!flutterEngine.plugins.has(SourceTrustPlugin::class.java)) {
            flutterEngine.plugins.add(SourceTrustPlugin())
        }
        downloads?.close()
        downloads = SafDownloadBridge(this, flutterEngine.dartExecutor.binaryMessenger)
        libraryScanner?.close()
        libraryScanner = SafLibraryScanner(this, flutterEngine.dartExecutor.binaryMessenger)
        lxFixture?.close()
        lxFixture = LxFixtureBridge(this, flutterEngine.dartExecutor.binaryMessenger)
    }

    private fun setPlaybackActive(active: Boolean) {
        if (active == playbackLock.isHeld) return
        if (active) playbackLock.acquire() else playbackLock.release()
    }

    // Only reached after Flutter has handled its own route stack. Finishing
    // this activity would also destroy the engine that owns the mpv session.
    override fun popSystemNavigator(): Boolean =
        playbackLock.isHeld && moveTaskToBack(true)

    override fun onConfigurationChanged(newConfig: Configuration) {
        super.onConfigurationChanged(newConfig)
        desktopLyrics?.displayChanged()
    }

    override fun onDestroy() {
        playbackChannel?.setMethodCallHandler(null)
        playbackChannel = null
        setPlaybackActive(false)
        desktopLyrics?.close()
        desktopLyrics = null
        downloads?.close()
        downloads = null
        libraryScanner?.close()
        libraryScanner = null
        lxFixture?.close()
        lxFixture = null
        super.onDestroy()
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (desktopLyrics?.onActivityResult(requestCode) == true) return
        if (downloads?.onActivityResult(requestCode, resultCode, data) == true) return
        if (lxFixture?.onActivityResult(requestCode, resultCode, data) == true) return
        super.onActivityResult(requestCode, resultCode, data)
    }
}

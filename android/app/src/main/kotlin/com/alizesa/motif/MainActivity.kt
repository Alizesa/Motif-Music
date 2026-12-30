package com.alizesa.motif

import android.content.Context
import android.content.Intent
import android.content.res.Configuration
import com.alizesa.motif.lyrics.DesktopLyricBridge
import com.alizesa.motif.network.SourceTrustPlugin
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.FlutterEngineCache

class MainActivity : FlutterActivity() {
    private companion object {
        const val PLAYBACK_ENGINE = "motif.playback"
    }

    private var desktopLyrics: DesktopLyricBridge? = null
    private var playback: PlaybackPlugin? = null
    private var songShare: SongShareBridge? = null

    override fun provideFlutterEngine(context: Context): FlutterEngine? {
        val cache = FlutterEngineCache.getInstance()
        return cache.get(PLAYBACK_ENGINE)?.also { cache.remove(PLAYBACK_ENGINE) }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val plugins = flutterEngine.plugins
        if (!plugins.has(SourceTrustPlugin::class.java)) plugins.add(SourceTrustPlugin())
        val plugin = plugins.get(PlaybackPlugin::class.java) as? PlaybackPlugin
            ?: PlaybackPlugin().also { plugins.add(it) }
        playback = plugin
        plugin.downloads.setActivity(this)
        plugin.lx.setActivity(this)
        desktopLyrics = DesktopLyricBridge(this, flutterEngine.dartExecutor.binaryMessenger)
        songShare = SongShareBridge(this, flutterEngine.dartExecutor.binaryMessenger)
    }

    override fun shouldDestroyEngineWithHost(): Boolean = playback?.active != true

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        // Flutter also sends detached to cached engines. A notification tap
        // reattaches the existing queue, including any pause since the swipe.
        if (!shouldDestroyEngineWithHost()) {
            FlutterEngineCache.getInstance().put(PLAYBACK_ENGINE, flutterEngine)
        }
        playback?.downloads?.setActivity(null)
        playback?.lx?.setActivity(null)
        desktopLyrics?.close()
        desktopLyrics = null
        songShare?.close()
        songShare = null
        super.cleanUpFlutterEngine(flutterEngine)
    }

    override fun popSystemNavigator(): Boolean =
        playback?.active == true && moveTaskToBack(true)

    override fun onConfigurationChanged(newConfig: Configuration) {
        super.onConfigurationChanged(newConfig)
        desktopLyrics?.displayChanged()
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (songShare?.onActivityResult(requestCode) == true) return
        if (desktopLyrics?.onActivityResult(requestCode) == true) return
        if (playback?.downloads?.onActivityResult(requestCode, resultCode, data) == true) return
        if (playback?.lx?.onActivityResult(requestCode, resultCode, data) == true) return
        super.onActivityResult(requestCode, resultCode, data)
    }
}

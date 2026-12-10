package com.alizesa.motif.network;

import io.flutter.embedding.engine.plugins.FlutterPlugin;
import io.flutter.plugin.common.BinaryMessenger;
import io.flutter.plugin.common.MethodChannel;
import io.flutter.plugin.common.StandardMethodCodec;

/** Source trust is a property of the profile, not the currently attached Activity. */
public final class SourceTrustPlugin implements FlutterPlugin {
    private MethodChannel channel;

    @Override
    public void onAttachedToEngine(FlutterPluginBinding binding) {
        BinaryMessenger messenger = binding.getBinaryMessenger();
        channel = new MethodChannel(messenger, "motif/source_trust", StandardMethodCodec.INSTANCE,
                messenger.makeBackgroundTaskQueue());
        channel.setMethodCallHandler((call, result) -> {
            if (!"sourceAnchors".equals(call.method)) {
                result.notImplemented();
                return;
            }
            try {
                String previous = call.arguments instanceof String ? (String) call.arguments : null;
                result.success(SourceTrustStore.read(previous));
            } catch (Exception unavailable) {
                result.error("store_unavailable", "Cannot read source CA store", null);
            }
        });
    }

    @Override
    public void onDetachedFromEngine(FlutterPluginBinding binding) {
        channel.setMethodCallHandler(null);
        channel = null;
    }
}

package com.alizesa.motif.lxprobe;

import android.app.Activity;
import android.app.Instrumentation;
import android.content.ComponentName;
import android.content.Context;
import android.content.Intent;
import android.content.ServiceConnection;
import android.os.Binder;
import android.os.Bundle;
import android.os.IBinder;
import android.os.Process;
import java.io.ByteArrayInputStream;
import java.io.File;
import java.io.IOException;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.net.InetAddress;
import java.net.ServerSocket;
import java.nio.charset.StandardCharsets;
import java.util.Arrays;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicInteger;

public final class IsolationInstrumentation extends Instrumentation {
    private static final int LARGE_SCRIPT = -1; // Test driver only, dispatched with startScript().

    @Override
    public void onCreate(Bundle arguments) {
        super.onCreate(arguments);
        start();
    }

    @Override
    public void onStart() {
        final Bundle result = new Bundle();
        int status = Activity.RESULT_CANCELED;
        try {
            runIsolationChecks();
            System.loadLibrary("motif_lx_probe");
            final int media = nativeRunMediaFixture();
            require(media == 0, "controlled libmpv fixture failed at gate " + media);
            result.putString("stream", "PASS Motif LX Android isolation and controlled media\n");
            status = Activity.RESULT_OK;
        } catch (Exception | LinkageError | AssertionError error) {
            result.putString("stream", "FAIL Motif LX Android isolation: " + error + "\n");
        }
        finish(status, result);
    }

    private void runIsolationChecks() throws Exception {
        final Context context = getTargetContext();
        final File canary = File.createTempFile("lx-probe-", ".tmp", context.getCacheDir());
        try {
            try (FileOutputStream stream = new FileOutputStream(canary)) {
                stream.write('M');
            }
            verifyHostCanary(canary);
            final InetAddress loopback = InetAddress.getByAddress(new byte[]{127, 0, 0, 1});
            try (ServerSocket listener = new ServerSocket(0, 1, loopback)) {
                final int port = listener.getLocalPort();
                runWorker(context, canary, port, ProbeService.RUN_FIXTURES, 0);
                runWorker(context, canary, port, ProbeService.STALL_FIXTURE, ProbeService.STALL_STARTED);
                runWorker(context, canary, port, ProbeService.RUN_FIXTURES, 0);
                runWorker(context, canary, port, ProbeService.PLAYBACK_FIXTURE, 0);
                runWorker(context, canary, port, ProbeService.PLAYBACK_TIMEOUT, ProbeService.PLAYBACK_TIMED_OUT);
                runWorker(context, canary, port, LARGE_SCRIPT, 0);
            }
            verifyHostCanary(canary);
        } finally {
            require(canary.delete(), "could not remove host-only fixture");
        }
    }

    private static void verifyHostCanary(File canary) throws Exception {
        try (FileInputStream stream = new FileInputStream(canary)) {
            require(stream.read() == 'M', "host cannot read its own fixture");
        }
    }

    private static void runWorker(Context context, File canary, int port, int fixture, int expected)
            throws Exception {
        final CompletableFuture<IBinder> ready = new CompletableFuture<>();
        final ServiceConnection connection = new ServiceConnection() {
            @Override
            public void onServiceConnected(ComponentName name, IBinder binder) {
                ready.complete(binder);
            }

            @Override
            public void onServiceDisconnected(ComponentName name) {}

            @Override
            public void onNullBinding(ComponentName name) {
                ready.completeExceptionally(new IllegalStateException("No sandbox binding"));
            }
        };
        final Intent intent = new Intent().setClassName(context.getPackageName(),
                "com.alizesa.motif.lxprobe.ProbeService");
        require(context.bindService(intent, connection, Context.BIND_AUTO_CREATE),
                "could not bind test service");
        try {
            final IBinder binder = ready.get(10, TimeUnit.SECONDS);
            final CompletableFuture<Void> exited = new CompletableFuture<>();
            final IBinder.DeathRecipient recipient = () -> exited.complete(null);
            binder.linkToDeath(recipient, 0);
            try {
                final IProbe worker = IProbe.Stub.asInterface(binder);
                final CompletableFuture<Integer> outcome = new CompletableFuture<>();
                final AtomicInteger catalogUid = new AtomicInteger();
                final LargeScriptBroker large = fixture == LARGE_SCRIPT ? new LargeScriptBroker(catalogUid) : null;
                final IProbeResult reporter = new IProbeResult.Stub() {
                    @Override
                    public void report(int code, int isolatedUid) {
                        if (isolatedUid > 0 && isolatedUid != Process.myUid()
                                && isolatedUid == Binder.getCallingUid()
                                && ((fixture != ProbeService.PLAYBACK_FIXTURE && large == null)
                                || catalogUid.get() == isolatedUid)) {
                            outcome.complete(code);
                        } else {
                            outcome.completeExceptionally(new IllegalStateException("Unverified worker UID"));
                        }
                    }
                };
                if (large != null) {
                    worker.startScript(canary.getAbsolutePath(), port, reporter, large);
                } else {
                    worker.start(fixture, canary.getAbsolutePath(), port, reporter, new IFixtureCatalog.Stub() {
                        @Override
                        public int query(int request) {
                            final int uid = Binder.getCallingUid();
                            return fixture == ProbeService.PLAYBACK_FIXTURE && request == 1
                                    && uid != Process.myUid() && uid > 0
                                    && catalogUid.compareAndSet(0, uid) ? 1 : -1;
                        }
                    });
                }
                final int code = outcome.get(large == null ? 8 : ProbeService.SCRIPT_WATCHDOG_SECONDS + 2, TimeUnit.SECONDS);
                if (large != null) require(large.verified, "Incomplete large-script reply");
                require(code == expected,
                        "sandbox or fixed QuickJS test returned " + code);
                if (fixture != ProbeService.STALL_FIXTURE) worker.stop();
                // Unbind and onServiceDisconnected are not evidence of exit.
                exited.get(8, TimeUnit.SECONDS);
            } finally {
                if (binder.isBinderAlive()) binder.unlinkToDeath(recipient, 0);
            }
        } finally {
            context.unbindService(connection);
        }
    }

    /** Real isolated UID, Binder parts, JNI and QuickJS. The handler is at EOF. */
    private static final class LargeScriptBroker extends IScriptBroker.Stub {
        private final AtomicInteger uid;
        private final byte[] script;
        private volatile boolean verified;

        LargeScriptBroker(AtomicInteger uid) throws IOException {
            this.uid = uid;
            final byte[] document = new byte[8 * 1024 * 1024];
            final byte[] header = "/*! @name 大音源 */\n/*".getBytes(StandardCharsets.UTF_8);
            final byte[] end = ("*/\nlx.on('request', async () => 'https://media.fixture.invalid/large');"
                    + "lx.send('inited',{sources:{tx:{type:'music',actions:['musicUrl'],qualitys:['128k']}}});")
                    .getBytes(StandardCharsets.UTF_8);
            Arrays.fill(document, (byte) ' ');
            System.arraycopy(header, 0, document, 0, header.length);
            System.arraycopy(end, 0, document, document.length - end.length, end.length);
            script = ScriptTransfer.read(new ByteArrayInputStream(document));
        }

        @Override public byte[] part(int index) {
            final int caller = Binder.getCallingUid();
            if (caller <= 0 || caller == Process.myUid()) return null;
            if (index == -1 && uid.compareAndSet(0, caller)) {
                return ("{\"env\":\"mobile\",\"info\":{},\"event\":{\"source\":\"tx\","
                        + "\"action\":\"musicUrl\",\"info\":{\"type\":\"128k\",\"musicInfo\":{}}}}")
                        .getBytes(StandardCharsets.UTF_8);
            }
            return caller == uid.get() ? ScriptTransfer.part(script, index) : null;
        }

        @Override public byte[] request(byte[] unused) { return null; }

        @Override public void publish(byte[] reply) {
            verified = Binder.getCallingUid() == uid.get() && Arrays.equals(reply,
                    "{\"url\":\"https://media.fixture.invalid/large\"}".getBytes(StandardCharsets.UTF_8));
        }
    }

    private static void require(boolean condition, String message) {
        if (!condition) throw new AssertionError(message);
    }

    private static native int nativeRunMediaFixture();
}

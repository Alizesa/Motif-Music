package com.alizesa.motif.lxprobe;

import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.util.Arrays;

/** Shared by the document picker and both ends of the isolated script broker. */
public final class ScriptTransfer {
    public static final int MAX_BYTES = 8 * 1024 * 1024;
    public static final int PART_BYTES = 32 * 1024;
    private static final int MAX_PARTS = (MAX_BYTES + PART_BYTES - 1) / PART_BYTES;

    private ScriptTransfer() {}

    public static final class TooLarge extends IOException {
        private static final long serialVersionUID = 1L;
    }

    /** The provider's reported size is optional. Reject on the first excess byte. */
    public static byte[] read(InputStream input) throws IOException {
        final ByteArrayOutputStream bytes = new ByteArrayOutputStream(PART_BYTES);
        final byte[] buffer = new byte[PART_BYTES];
        while (true) {
            final int remaining = MAX_BYTES - bytes.size();
            final int count = input.read(buffer, 0, Math.min(buffer.length, remaining + 1));
            if (count == -1) return bytes.toByteArray();
            if (count <= 0) throw new IOException("Document read failed");
            if (count > remaining) throw new TooLarge();
            bytes.write(buffer, 0, count);
        }
    }

    /** Binder carries at most one part, including a separate empty EOF part. */
    public static byte[] part(byte[] script, int index) {
        if (script.length == 0 || script.length > MAX_BYTES || index < 0 || index > MAX_PARTS) return null;
        final int from = index * PART_BYTES;
        if (from >= script.length) return new byte[0];
        return Arrays.copyOfRange(script, from, Math.min(from + PART_BYTES, script.length));
    }

    @FunctionalInterface
    interface Parts<E extends Exception> { byte[] get(int index) throws E; }

    static <E extends Exception> byte[] collect(Parts<E> source) throws E {
        final ByteArrayOutputStream bytes = new ByteArrayOutputStream(PART_BYTES);
        for (int i = 0; i <= MAX_PARTS; i++) {
            final byte[] part = source.get(i);
            if (part == null || part.length > PART_BYTES || part.length > MAX_BYTES - bytes.size()) return null;
            if (part.length == 0) return bytes.size() == 0 ? null : bytes.toByteArray();
            if (bytes.size() % PART_BYTES != 0) return null; // Only EOF can follow a short final part.
            bytes.write(part, 0, part.length);
        }
        return null;
    }
}

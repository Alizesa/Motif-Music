package com.alizesa.motif.network;

import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.security.GeneralSecurityException;
import java.security.KeyStore;
import java.security.MessageDigest;
import java.security.cert.Certificate;
import java.security.cert.X509Certificate;
import java.util.ArrayList;
import java.util.Enumeration;
import java.util.HashMap;
import java.util.Map;
import java.util.TreeMap;

/** Enabled trust entries in the current Android profile. No input certificates or private keys. */
public final class SourceTrustStore {
    private SourceTrustStore() {}

    public static Map<String, Object> read(String previous) throws GeneralSecurityException, IOException {
        KeyStore store = KeyStore.getInstance("AndroidCAStore");
        store.load(null);
        return snapshot(store, previous);
    }

    static Map<String, Object> snapshot(KeyStore store, String previous) throws GeneralSecurityException {
        MessageDigest sha = MessageDigest.getInstance("SHA-256");
        TreeMap<String, byte[]> anchors = new TreeMap<>();
        Enumeration<String> aliases = store.aliases();
        while (aliases.hasMoreElements()) {
            String alias = aliases.nextElement();
            boolean system = alias.startsWith("system:");
            if ((!system && !alias.startsWith("user:")) || !store.isCertificateEntry(alias)) continue;
            Certificate entry = store.getCertificate(alias);
            if (!(entry instanceof X509Certificate)) continue;
            X509Certificate ca = (X509Certificate) entry;
            boolean[] usage = ca.getKeyUsage();
            if (usage != null && (usage.length <= 5 || !usage[5])) continue;
            try {
                ca.checkValidity();
                if (ca.getBasicConstraints() < 0) {
                    // Some historical system roots predate the CA extension. Only
                    // an explicit, self-signed legacy SYSTEM anchor qualifies.
                    if (!system || ca.getVersion() >= 3 || !ca.getSubjectX500Principal().equals(ca.getIssuerX500Principal())) continue;
                    ca.verify(ca.getPublicKey());
                }
                byte[] der = ca.getEncoded();
                anchors.put(hex(sha.digest(der)), der);
            } catch (GeneralSecurityException ignored) {
                // One expired, invalid or unreadable CA is not a reason to trust it
                // or to lose the other usable entries.
            }
        }
        // Stable over alias ordering/duplicates. Recheck on each new hop, but
        // don't send the (usually identical) entire system store over the channel.
        for (String digest : anchors.keySet()) sha.update(digest.getBytes(StandardCharsets.US_ASCII));
        String revision = hex(sha.digest());
        Map<String, Object> result = new HashMap<>();
        result.put("revision", revision);
        if (!revision.equals(previous)) result.put("roots", new ArrayList<>(anchors.values()));
        return result;
    }

    private static String hex(byte[] bytes) {
        final String digits = "0123456789abcdef";
        StringBuilder s = new StringBuilder(bytes.length * 2);
        for (byte b : bytes) s.append(digits.charAt((b & 255) >> 4)).append(digits.charAt(b & 15));
        return s.toString();
    }
}

package com.alizesa.motif.network;

import java.io.IOException;
import java.security.GeneralSecurityException;
import java.security.KeyStore;
import java.security.cert.Certificate;
import java.security.cert.CertificateException;
import java.security.cert.X509Certificate;
import java.util.ArrayList;
import java.util.Enumeration;
import java.util.List;

/** Public CA certificates only. Never access a private key or accept input from a script. */
public final class UserCertificateStore {
    private UserCertificateStore() {}

    public static List<byte[]> read() throws GeneralSecurityException, IOException {
        KeyStore store = KeyStore.getInstance("AndroidCAStore");
        store.load(null);
        return userRoots(store);
    }

    static List<byte[]> userRoots(KeyStore store) throws GeneralSecurityException {
        List<byte[]> roots = new ArrayList<>();
        Enumeration<String> aliases = store.aliases();
        while (aliases.hasMoreElements()) {
            String alias = aliases.nextElement();
            // AndroidCAStore exposes enabled system: and user: trust entries.
            // Dart already supplies the former. Personal/client key stores are not CAs.
            if (!alias.startsWith("user:") || !store.isCertificateEntry(alias)) continue;
            Certificate entry = store.getCertificate(alias);
            if (!(entry instanceof X509Certificate)) continue;
            X509Certificate ca = (X509Certificate) entry;
            if (ca.getBasicConstraints() < 0) continue;
            boolean[] usage = ca.getKeyUsage();
            if (usage != null && (usage.length <= 5 || !usage[5])) continue;
            try {
                ca.checkValidity();
                roots.add(ca.getEncoded());
            } catch (CertificateException ignored) {
                // One expired or unreadable entry must not hide other installed CAs.
            }
        }
        return roots;
    }
}

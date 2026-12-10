package com.alizesa.motif.network;

import java.nio.file.Files;
import java.nio.file.Path;
import java.security.KeyPairGenerator;
import java.security.KeyStore;
import java.security.cert.CertificateFactory;
import java.security.cert.X509Certificate;
import java.util.Arrays;
import java.util.Base64;
import java.util.List;
import java.util.Map;

/** Plain-JDK contract: all inputs are temporary public test certificates. */
public final class SourceTrustStoreContract {
    private static X509Certificate cert(String file) throws Exception {
        try (var in = Files.newInputStream(Path.of(file))) {
            return (X509Certificate) CertificateFactory.getInstance("X.509").generateCertificate(in);
        }
    }

    private static void check(boolean ok) { if (!ok) throw new AssertionError("CA snapshot contract"); }

    public static void main(String[] args) throws Exception {
        var root = cert(args[0]); var other = cert(args[1]); var leaf = cert(args[2]);
        var store = KeyStore.getInstance("JKS"); store.load(null, null);
        store.setCertificateEntry("system:test", root);
        store.setCertificateEntry("user:leaf", leaf);
        store.setCertificateEntry("system:expired", cert(args[3]));
        store.setCertificateEntry("user:no-signing", cert(args[4]));
        store.setCertificateEntry("else:other", other);
        var pair = KeyPairGenerator.getInstance("EC").generateKeyPair();
        store.setKeyEntry("user:client", pair.getPrivate(), "fixture".toCharArray(),
                new java.security.cert.Certificate[]{other});
        Map<String, Object> first = SourceTrustStore.snapshot(store, null);
        String rev = (String) first.get("revision"); var roots = (List<?>) first.get("roots");
        check(rev.matches("[a-f0-9]{64}") && roots.size() == 1 && Arrays.equals(root.getEncoded(), (byte[]) roots.get(0)));
        store.setCertificateEntry("user:duplicate", root);
        check(SourceTrustStore.snapshot(store, rev).equals(Map.of("revision",rev)));
        store.setCertificateEntry("user:other", other);
        Map<String,Object> both = SourceTrustStore.snapshot(store,rev);
        check(!rev.equals(both.get("revision")) && ((List<?>) both.get("roots")).size()==2);
        store.deleteEntry("user:duplicate"); store.deleteEntry("user:other");
        // A new CA under the same OS alias is not an unchanged snapshot.
        store.setCertificateEntry("system:test", other);
        Map<String,Object> changed = SourceTrustStore.snapshot(store,rev);
        check(!rev.equals(changed.get("revision")) && Arrays.equals(other.getEncoded(), (byte[])((List<?>)changed.get("roots")).get(0)));
        store.deleteEntry("system:test");
        Map<String,Object> empty = SourceTrustStore.snapshot(store,rev);
        check(((List<?>)empty.get("roots")).isEmpty() && !rev.equals(empty.get("revision")));
        // Only the ephemeral fixture CA goes back to the test channel.
        System.out.println(rev); System.out.println(Base64.getEncoder().encodeToString((byte[])roots.get(0)));
        System.out.println(empty.get("revision"));
    }
}

package io.piuzxa.jaecxh;

import com.android.apksig.ApkSigner;
import com.android.apksig.ApkSigner.SignerConfig;

import java.io.File;
import java.security.PrivateKey;
import java.security.cert.X509Certificate;
import java.util.Arrays;
import java.util.Collections;

/**
 * On-device APK signing with Google's apksig library (Apache-2.0; the classes
 * are dexed in from build-tools' apksigner.jar at package time — see
 * THIRD-PARTY.md). Signs v1+v2+v3 with the bundled tool key.
 */
final class Signing {

    private Signing() {}

    static void sign(File input, File output, String alias, PrivateKey key,
                     X509Certificate[] chain) throws Exception {
        SignerConfig config = new SignerConfig.Builder(alias, key,
                Arrays.asList(chain)).build();
        ApkSigner signer = new ApkSigner.Builder(Collections.singletonList(config))
                .setInputApk(input)
                .setOutputApk(output)
                .setMinSdkVersion(24)
                .setV1SigningEnabled(true)
                .setV2SigningEnabled(true)
                .setV3SigningEnabled(true)
                .setV4SigningEnabled(false)
                .build();
        signer.sign();
    }
}

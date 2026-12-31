package io.piuzxa.jaecxh;

/**
 * JNI surface for the Rust patch core (libpatchcore.so).
 *
 * All methods return JSON:
 *   identify  -> {ok, is_target, version, hotfix, roster[], mod_override, strategy, markers[], notes[], entries}
 *   patch     -> {ok, strategy, kept, replaced, added, deleted, entries, bytes, log[], payload_files[]}
 *   modzip    -> {ok, files, path}
 * On failure: {ok:false, error:"..."}
 */
public final class PatchCore {
    static {
        System.loadLibrary("patchcore");
    }

    private PatchCore() {}

    public static native String identify(String apkPath);

    public static native String patch(String apkPath, String outPath, String strategy);

    public static native String exportModzip(String outPath);
}

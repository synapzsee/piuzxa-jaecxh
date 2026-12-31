package io.piuzxa.jaecxh;

import android.app.Activity;
import android.content.Intent;
import android.net.Uri;
import android.os.Bundle;
import android.view.Gravity;
import android.view.View;
import android.widget.ArrayAdapter;
import android.widget.Button;
import android.widget.LinearLayout;
import android.widget.ProgressBar;
import android.widget.ScrollView;
import android.widget.Spinner;
import android.widget.TextView;

import org.json.JSONArray;
import org.json.JSONObject;

import java.io.File;
import java.io.FileOutputStream;
import java.io.InputStream;
import java.io.OutputStream;
import java.util.Arrays;

/**
 * Single-activity tool UI, built entirely in code (no XML layouts, no
 * AndroidX). Everything runs offline: pick an APK, inspect it, patch it,
 * sign it with the bundled tool key, save it wherever the user points.
 */
public class MainActivity extends Activity {

    private static final int REQ_OPEN = 101;
    private static final int REQ_CREATE_PATCH = 102;
    private static final int REQ_CREATE_MODZIP = 103;

    static final String KEY_ALIAS = "pzx";
    static final char[] KEY_PASS = "pzx-tool-key-2026".toCharArray();

    private TextView infoView;
    private TextView logView;
    private Button patchButton;
    private Button modzipButton;
    private Button openButton;
    private Spinner strategySpinner;
    private ProgressBar progress;

    private String pickedPath = null;
    private boolean targetOk = false;
    private Uri createUri = null;
    private boolean busy = false;

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        setContentView(buildUi());
        log("ready. pick an apk to inspect.");
    }

    private View buildUi() {
        LinearLayout root = new LinearLayout(this);
        root.setOrientation(LinearLayout.VERTICAL);
        int pad = dp(16);
        root.setPadding(pad, pad, pad, pad);

        TextView title = new TextView(this);
        title.setText("Piuzxa");
        title.setTextSize(22f);
        title.setPadding(0, 0, 0, dp(2));
        root.addView(title);

        TextView sub = new TextView(this);
        sub.setText("offline apk tool — inspect, patch, export");
        sub.setTextSize(13f);
        root.addView(sub);

        openButton = new Button(this);
        openButton.setText("Select APK");
        openButton.setOnClickListener(new View.OnClickListener() {
            @Override public void onClick(View v) { pickApk(); }
        });
        root.addView(openButton);

        infoView = new TextView(this);
        infoView.setTextSize(13f);
        infoView.setPadding(0, dp(8), 0, dp(8));
        infoView.setText("no apk selected");
        root.addView(infoView);

        LinearLayout stratRow = new LinearLayout(this);
        stratRow.setOrientation(LinearLayout.HORIZONTAL);
        stratRow.setGravity(Gravity.CENTER_VERTICAL);
        TextView stratLabel = new TextView(this);
        stratLabel.setText("Strategy: ");
        stratRow.addView(stratLabel);
        strategySpinner = new Spinner(this);
        strategySpinner.setAdapter(new ArrayAdapter<>(this,
                android.R.layout.simple_spinner_dropdown_item,
                new String[]{"auto", "A: stub replace", "B: global inject", "C: boot inject"}));
        LinearLayout.LayoutParams sp = new LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT);
        stratRow.addView(strategySpinner, sp);
        root.addView(stratRow);

        progress = new ProgressBar(this);
        progress.setVisibility(View.GONE);
        root.addView(progress);

        patchButton = new Button(this);
        patchButton.setText("Patch");
        patchButton.setEnabled(false);
        patchButton.setOnClickListener(new View.OnClickListener() {
            @Override public void onClick(View v) { startPatch(); }
        });
        root.addView(patchButton);

        modzipButton = new Button(this);
        modzipButton.setText("Export mod zip (Mode B)");
        modzipButton.setOnClickListener(new View.OnClickListener() {
            @Override public void onClick(View v) { startModzip(); }
        });
        root.addView(modzipButton);

        ScrollView scroll = new ScrollView(this);
        logView = new TextView(this);
        logView.setTextSize(12f);
        logView.setTextIsSelectable(true);
        scroll.addView(logView);
        LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT, 0, 1f);
        lp.topMargin = dp(8);
        root.addView(scroll, lp);

        return root;
    }

    // ---------------------------------------------------------------- flows

    private void pickApk() {
        if (busy) return;
        Intent i = new Intent(Intent.ACTION_OPEN_DOCUMENT);
        i.addCategory(Intent.CATEGORY_OPENABLE);
        i.setType("application/vnd.android.package-archive");
        try {
            startActivityForResult(i, REQ_OPEN);
        } catch (Exception e) {
            i.setType("*/*");
            startActivityForResult(i, REQ_OPEN);
        }
    }

    @Override
    protected void onActivityResult(int req, int res, Intent data) {
        super.onActivityResult(req, res, data);
        if (res != RESULT_OK || data == null || data.getData() == null) {
            log("cancelled or empty result");
            return;
        }
        Uri uri = data.getData();
        if (req == REQ_OPEN) {
            handlePicked(uri);
        } else if (req == REQ_CREATE_PATCH || req == REQ_CREATE_MODZIP) {
            createUri = uri;
            finishOutput();
        }
    }

    private void handlePicked(final Uri uri) {
        setBusy(true, "copying...");
        new Thread(new Runnable() {
            @Override public void run() {
                try {
                    File dst = new File(getCacheDir(), "input.apk");
                    copy(uri, dst);
                    pickedPath = dst.getAbsolutePath();
                    String json = PatchCore.identify(pickedPath);
                    final JSONObject o = new JSONObject(json);
                    targetOk = o.optBoolean("ok", false);
                    runOnUiThread(new Runnable() {
                        @Override public void run() {
                            showIdentify(o);
                            setBusy(false, "");
                        }
                    });
                } catch (final Exception e) {
                    runOnUiThread(new Runnable() {
                        @Override public void run() {
                            log("identify failed: " + e);
                            setBusy(false, "");
                        }
                    });
                }
            }
        }).start();
    }

    private void showIdentify(JSONObject o) {
        StringBuilder sb = new StringBuilder();
        if (!o.optBoolean("ok", false)) {
            sb.append("NOT the expected structure.\n");
            sb.append("markers: ").append(join(o.optJSONArray("markers"))).append("\n");
            sb.append("notes: ").append(join(o.optJSONArray("notes")));
            patchButton.setEnabled(false);
        } else {
            sb.append("version: ").append(o.optString("version", "?"))
              .append(o.optString("hotfix", "")).append("\n");
            sb.append("roster: ").append(join(o.optJSONArray("roster"))).append("\n");
            sb.append("hook state: ").append(o.optString("mod_override", "?")).append("\n");
            sb.append("strategy: ").append(String.valueOf(o.opt("strategy"))).append("\n");
            sb.append("entries: ").append(o.optLong("entries"));
            patchButton.setEnabled(true);
        }
        infoView.setText(sb.toString());
        log("identified: " + (o.optBoolean("ok", false) ? "target confirmed" : "not a target"));
    }

    private String join(JSONArray a) {
        if (a == null) return "[]";
        StringBuilder sb = new StringBuilder("[");
        for (int i = 0; i < a.length(); i++) {
            if (i > 0) sb.append(", ");
            sb.append(a.optString(i));
        }
        return sb.append("]").toString();
    }

    private void startPatch() {
        if (busy || !targetOk || pickedPath == null) return;
        Intent i = new Intent(Intent.ACTION_CREATE_DOCUMENT);
        i.addCategory(Intent.CATEGORY_OPENABLE);
        i.setType("application/vnd.android.package-archive");
        i.putExtra(Intent.EXTRA_TITLE, "patched-output.apk");
        startActivityForResult(i, REQ_CREATE_PATCH);
    }

    private void startModzip() {
        if (busy) return;
        Intent i = new Intent(Intent.ACTION_CREATE_DOCUMENT);
        i.addCategory(Intent.CATEGORY_OPENABLE);
        i.setType("application/zip");
        i.putExtra(Intent.EXTRA_TITLE, "pzx-mod.zip");
        startActivityForResult(i, REQ_CREATE_MODZIP);
    }

    private void finishOutput() {
        if (createUri == null) return;
        final Uri out = createUri;
        createUri = null;
        final boolean doPatch = (out.getLastPathSegment() != null
                && out.getLastPathSegment().contains("patched"));
        setBusy(true, doPatch ? "patching..." : "exporting...");
        new Thread(new Runnable() {
            @Override public void run() {
                try {
                    File tmp = new File(getCacheDir(), doPatch ? "out-unsigned.apk" : "out-mod.zip");
                    if (doPatch) {
                        String strat = ((String) strategySpinner.getSelectedItem()).startsWith("A") ? "A"
                                : ((String) strategySpinner.getSelectedItem()).startsWith("B") ? "B"
                                : ((String) strategySpinner.getSelectedItem()).startsWith("C") ? "C"
                                : "auto";
                        String json = PatchCore.patch(pickedPath, tmp.getAbsolutePath(), strat);
                        final JSONObject o = new JSONObject(json);
                        if (!o.optBoolean("ok", false)) {
                            fail(o.optString("error", "patch failed"));
                            return;
                        }
                        log("patch ok: strategy=" + o.optString("strategy")
                                + " kept=" + o.optInt("kept")
                                + " replaced=" + o.optInt("replaced")
                                + " added=" + o.optInt("added")
                                + " entries=" + o.optInt("entries")
                                + " bytes=" + o.optLong("bytes"));
                        JSONArray logs = o.optJSONArray("log");
                        if (logs != null) {
                            for (int i = 0; i < logs.length(); i++) log("  " + logs.optString(i));
                        }
                        setBusy(true, "signing...");
                        File signed = new File(getCacheDir(), "out-signed.apk");
                        signApk(tmp, signed);
                        copyFile(signed, out);
                        log("saved patched apk to the chosen location");
                    } else {
                        String json = PatchCore.exportModzip(tmp.getAbsolutePath());
                        final JSONObject o = new JSONObject(json);
                        if (!o.optBoolean("ok", false)) {
                            fail(o.optString("error", "modzip failed"));
                            return;
                        }
                        copyFile(tmp, out);
                        log("saved mod zip (" + o.optInt("files") + " files) to the chosen location");
                        log("install: copy the zip into the game's mods folder (user data dir) via a file manager, then restart the game");
                    }
                    runOnUiThread(new Runnable() {
                        @Override public void run() { setBusy(false, ""); }
                    });
                } catch (final Exception e) {
                    fail(String.valueOf(e));
                }
            }
        }).start();
    }

    private void fail(final String msg) {
        log("FAILED: " + msg);
        runOnUiThread(new Runnable() {
            @Override public void run() { setBusy(false, ""); }
        });
    }

    // ---------------------------------------------------------------- signing

    /**
     * Signs `unsigned` into `signed` with the bundled tool key using Google's
     * apksig library (Apache-2.0, dexed in from build-tools at package time).
     * v1+v2+v3 via the signer defaults for the file's manifest levels.
     */
    private void signApk(File unsigned, File signed) throws Exception {
        File ks = new File(getCacheDir(), "tool.jks");
        if (!ks.exists()) {
            try (InputStream in = getAssets().open("tool.jks");
                 OutputStream out = new FileOutputStream(ks)) {
                byte[] buf = new byte[8192];
                int n;
                while ((n = in.read(buf)) > 0) out.write(buf, 0, n);
            }
        }
        java.security.KeyStore store = java.security.KeyStore.getInstance("PKCS12");
        try (InputStream in = new java.io.FileInputStream(ks)) {
            store.load(in, KEY_PASS);
        }
        java.security.PrivateKey pk = (java.security.PrivateKey) store.getKey(KEY_ALIAS, KEY_PASS);
        java.security.cert.X509Certificate[] chain = new java.security.cert.X509Certificate[] {
                (java.security.cert.X509Certificate) store.getCertificate(KEY_ALIAS)
        };
        Signing.sign(unsigned, signed, KEY_ALIAS, pk, chain);
    }

    // ---------------------------------------------------------------- helpers

    private void setBusy(final boolean b, final String status) {
        busy = b;
        runOnUiThread(new Runnable() {
            @Override public void run() {
                progress.setVisibility(b ? View.VISIBLE : View.GONE);
                openButton.setEnabled(!b);
                patchButton.setEnabled(!b && targetOk);
                modzipButton.setEnabled(!b);
                if (b && !status.isEmpty()) log(status);
            }
        });
    }

    private void log(final String line) {
        runOnUiThread(new Runnable() {
            @Override public void run() {
                logView.append(line + "\n");
            }
        });
    }

    private void copy(Uri uri, File dst) throws Exception {
        try (InputStream in = getContentResolver().openInputStream(uri);
             OutputStream out = new FileOutputStream(dst)) {
            if (in == null) throw new Exception("cannot open " + uri);
            byte[] buf = new byte[1 << 20];
            int n;
            while ((n = in.read(buf)) > 0) out.write(buf, 0, n);
        }
    }

    private void copyFile(File src, Uri dst) throws Exception {
        try (OutputStream out = getContentResolver().openOutputStream(dst, "rw")) {
            if (out == null) throw new Exception("cannot open " + dst);
            try (InputStream in = new java.io.FileInputStream(src)) {
                byte[] buf = new byte[1 << 20];
                int n;
                while ((n = in.read(buf)) > 0) out.write(buf, 0, n);
            }
        }
    }

    private int dp(int v) {
        return Math.round(getResources().getDisplayMetrics().density * v);
    }
}

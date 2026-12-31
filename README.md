# piuzxa-jaecxh

Offline tooling. No network access, no telemetry, no runtime dependencies.

## Layout

- `core/` — Rust library + host CLI (archive parsing, inspection, surgical rewrite)
- `app/` — Android app shell (framework Java only, no AndroidX; JNI to the core)
- `payload/` — embedded runtime payload scripts
- `keys/` — tool signing keystore (see Key below)
- `docs/` — architecture notes
- `build.sh` — one-shot APK build (prerequisites in the script header)
- `test.sh` — host-side test suite + a full patch/sign/verify round

## Building

Run `./build.sh`. Everything executes locally. The only emulated step is
`qemu-x86_64` for the x86_64-only host tools (`aapt2`, `zipalign`) running
against a Debian glibc root; the Rust cross-link uses the native `rust-lld`.

## Key

`keys/tool.jks` is a committed tool key with a debug-keystore posture: it is
not a secret, and anyone can regenerate it:

```
keytool -genkeypair -keystore keys/tool.jks -storetype PKCS12 \
  -keyalg RSA -keysize 2048 -validity 10950 -alias pzx \
  -storepass pzx-tool-key-2026 -keypass pzx-tool-key-2026 \
  -dname "CN=Piuzxa Tool, O=Piuzxa, C=US"
```

It signs both this app (via `apksigner`) and everything it produces.

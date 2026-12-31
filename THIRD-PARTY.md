# Third-party components

- **apksig / apksigner** (Google) — Apache License 2.0. Not vendored here:
  the build dexes the classes from the locally installed Android
  build-tools (`lib/apksigner.jar`) at package time. Used for on-device
  APK signing (schemes v1/v2/v3).
- **Android build-tools / platform SDK** (Google) — used at build time only
  (`aapt2`, `d8`, `zipalign`, `apksigner`, `android.jar`). Not redistributed.
- **Rust toolchain** (rust-lang) — Apache-2.0/MIT. Host and cross compiler.

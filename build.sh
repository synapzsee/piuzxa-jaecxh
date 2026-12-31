#!/bin/sh
# One-shot build for the patcher APK. Fully offline, fully local.
#
# Pipeline:
#   1. Rust core   -> libpatchcore.so (aarch64-linux-android; native rust-lld
#                     link via the wrapper — no qemu in this step)
#   2. Java app    -> javac (JDK17) -> d8 (+ apksigner.jar's apksig classes)
#   3. aapt2 link  -> base.apk (AXML manifest + assets; aapt2 runs under
#                     qemu-x86_64 with the Debian glibc root)
#   4. merge       -> classes.dex + lib/arm64-v8a/libpatchcore.so into base
#                     (host-built patchcore-cli `add`)
#   5. zipalign    -> -P 16 (under qemu)
#   6. apksigner   -> v1+v2+v3 with keys/tool.jks (host java)
#   7. verify      -> apksigner verify + zip test
#
# Prereqs (see docs/ARCHITECTURE.md): rustup + aarch64-linux-android target,
# NDK r27c (sysroot data only), qemu-x86_64 + glibc root, JDK 17,
# Android build-tools r36.1 + platform-36 under /root/.cache/and-code-tools.
set -e
ROOT=$(cd "$(dirname "$0")" && pwd)
TOOLS=/root/.cache/and-code-tools
JAVA=/usr/lib/jvm/java-17-openjdk/bin
BT=$TOOLS/android/android-16
PLATFORM=$TOOLS/android/android-36
GR=$TOOLS/glibcroot
Q="qemu-x86_64 -L $GR"
KS=$ROOT/keys/tool.jks
KSPASS=pzx-tool-key-2026
ALIAS=pzx
BUILD=$ROOT/build

rm -rf "$BUILD"
mkdir -p "$BUILD/dex" "$BUILD/assets" "$BUILD/so"

echo '[1/7] rust core (android)'
. /root/.cargo/env
cd "$ROOT/core"
cargo build --release --lib --target aarch64-linux-android
# host build of the CLI used for the merge step
cargo build --release
cp target/aarch64-linux-android/release/libpatchcore.so "$BUILD/so/libpatchcore.so"

echo '[2/7] java app + apksig dex'
mkdir -p "$BUILD/classes"
"$JAVA/javac" --release 11 -classpath "$PLATFORM/android.jar:$BT/lib/apksigner.jar" -d "$BUILD/classes" \
	$(find "$ROOT/app/src" -name '*.java')
export PATH="$JAVA:$PATH"
"$BT/d8" --release --min-api 24 --lib "$PLATFORM/android.jar" --output "$BUILD/dex" \
	$(find "$BUILD/classes" -name '*.class') "$BT/lib/apksigner.jar"

echo '[3/7] aapt2 link (qemu)'
cp "$ROOT/app/AndroidManifest.xml" "$BUILD/AndroidManifest.xml"
cp "$KS" "$BUILD/assets/tool.jks"
$Q "$BT/aapt2" link --manifest "$BUILD/AndroidManifest.xml" \
	-I "$PLATFORM/android.jar" -A "$BUILD/assets" \
	--min-sdk-version 24 --target-sdk-version 36 \
	-o "$BUILD/base.apk"

echo '[4/7] merge dex + so'
ARGS=""
for d in "$BUILD"/dex/classes*.dex; do
	n=$(basename "$d")
	ARGS="$ARGS $n=$d"
done
mkdir -p "$BUILD/so/arm64"
cp "$BUILD/so/libpatchcore.so" "$BUILD/so/arm64/libpatchcore.so"
ARGS="$ARGS lib/arm64-v8a/libpatchcore.so=$BUILD/so/arm64/libpatchcore.so"
# shellcheck disable=SC2086
"$ROOT/core/target/release/patchcore-cli" add "$BUILD/base.apk" "$BUILD/merged.apk" $ARGS

echo '[5/7] zipalign (qemu)'
$Q "$BT/zipalign" -P 16 -f 4 "$BUILD/merged.apk" "$BUILD/aligned.apk"

echo '[6/7] sign v1+v2+v3'
"$JAVA/java" -jar "$BT/lib/apksigner.jar" sign \
	--ks "$KS" --ks-pass "pass:$KSPASS" --ks-key-alias "$ALIAS" \
	--out "$BUILD/piuzxa.apk" "$BUILD/aligned.apk"

echo '[7/7] verify'
"$JAVA/java" -jar "$BT/lib/apksigner.jar" verify --print-certs "$BUILD/piuzxa.apk" 2>&1 | head -8
unzip -t "$BUILD/piuzxa.apk" > /dev/null && echo 'zip structure ok'
ls -la "$BUILD/piuzxa.apk"
echo "BUILD OK: $BUILD/piuzxa.apk"

#!/bin/sh
# Host-side verification: rust unit/integration tests, then a full
# patch -> sign -> verify round on a real input APK.
#
# usage: test.sh [path-to-input.apk]
set -e
ROOT=$(cd "$(dirname "$0")" && pwd)
APK=${1:-/workspace/YOMI_Hustle/Your-Only-Move-Is-Hustle-v1.11.5.1.apk}
TOOLS=/root/.cache/and-code-tools
BT=$TOOLS/android/android-16
JAVA=/usr/lib/jvm/java-17-openjdk/bin
KS=$ROOT/keys/tool.jks
KSPASS=pzx-tool-key-2026
OUT=/tmp/opencode/patched-test.apk
OUTS=/tmp/opencode/patched-signed.apk

. /root/.cargo/env
cd "$ROOT/core"

echo '== cargo test (host)'
PZX_TEST_APK="$APK" cargo test 2>&1 | tail -4

echo '== host CLI build'
cargo build --release 2>&1 | tail -1

echo '== identify'
./target/release/patchcore-cli identify "$APK"

echo '== patch (auto strategy)'
rm -f "$OUT" "$OUTS"
./target/release/patchcore-cli patch "$APK" "$OUT" --strategy auto

echo '== zip structure'
unzip -t "$OUT" > /dev/null && echo 'zip ok'

echo '== sign + verify with the tool key'
"$JAVA/java" -jar "$BT/lib/apksigner.jar" sign \
	--ks "$KS" --ks-pass "pass:$KSPASS" --ks-key-alias pzx \
	--out "$OUTS" "$OUT"
"$JAVA/java" -jar "$BT/lib/apksigner.jar" verify --print-certs "$OUTS" 2>&1 | head -6

echo '== patched archive contents (pzx entries)'
unzip -l "$OUT" | grep -E 'pzx|ModOverride' | head -15
ls -la "$OUT" "$OUTS"
echo 'TEST OK'

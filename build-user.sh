#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 The LineageOS Project
# SPDX-License-Identifier: Apache-2.0
#
# build-user.sh — Build the Dialer as a *user app* (no AOSP tree required).
#
# What it does:
#   1. Checks/sets up toolchain (Java 17, Android SDK build-tools, platform SDK).
#   2. Gathers AOSP-hidden dependencies from Maven Central into libs/.
#   3. Generates R.java for every resource_dirs entry in Android.bp
#      (with --extra-packages so @package references resolve) and merges
#      all res/ dirs into a single overlay tree.
#   4. Compiles java/** sources + generated R with javac (annotation
#      processors: Dagger2, AutoValue, Glide; rootcomponentprocessor is
#      skipped — see NOTES.md).
#   5. D8 -> dex, zipalign, sign with a local debug key.
#
# Output: out/AxionDialer.apk  (package com.axion.dialer; install:
#           adb install -r out/AxionDialer.apk)
#
# Limitations vs. Soong build (documented in out/NOTES.md):
#   - Signed with a debug key => cannot replace the privileged system
#     Dialer via OTA-style updates; install as a normal user app. Some
#     privileged-only features (e.g. default-dialer carrier privileges)
#     will be limited.
#   - The AOSP-internal APIs used by this app (com.android.internal.*)
#     are compiled against the hidden-API stub jar; on stock ROMs those
#     calls may fail at runtime (greylist/blacklist).

set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT="$REPO/out"
LIBS="$REPO/libs"
BUILD="$OUT/build"
SDK="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-$HOME/Android/Sdk}}"
MIN_SDK=29          # keep in sync with build.gradle MIN_SDK if added
TARGET_SDK=35
AAPT_VER="${AAPT_VERSION:-35.0.0}"
STUB_URL="${HIDDEN_API_STUB:-https://raw.githubusercontent.com/Reginer/aosp-android-jar/android14/platform_34.jar}"
APKSIGNER_PASS="android"

# Package rename: build from a rewritten copy so the app installs alongside
# (and never conflicts with) the system dialer com.android.dialer.
APP_PACKAGE="${APP_PACKAGE:-com.axion.dialer}"
SRC_TREE="$OUT/pkg-$APP_PACKAGE"   # regenerated every build
ROOT="$SRC_TREE"                   # everything below operates on the renamed tree
APK_NAME="AxionDialer.apk"

RED=$'\033[31m'; GRN=$'\033[32m'; YLW=$'\033[33m'; NC=$'\033[0m'
info()  { echo "${GRN}[build]${NC} $*"; }
warn()  { echo "${YLW}[warn ]${NC} $*"; }
die()   { echo "${RED}[error]${NC} $*" >&2; exit 1; }

usage() {
    cat <<EOF
Usage: ./build-user.sh [command]
Commands:
  (default)   Build out/AxionDialer.apk (package com.axion.dialer, renamed
              from com.android.dialer so it coexists with the system dialer)
  setup-sdk   Download Android cmdline-tools into \$SDK_ROOT (default
              \$HOME/Android/Sdk) and install build-tools;$AAPT_VER +
              platforms;android-$TARGET_SDK via sdkmanager.
  clean       Remove out/ and libs/ caches.
Environment:
  ANDROID_HOME / ANDROID_SDK_ROOT / SDK_ROOT   SDK location
  APP_PACKAGE                                  app package (default com.axion.dialer)
  AAPT_VERSION                                 build-tools version (default $AAPT_VER)
NOTE: The SDK directory must be writable by your user. If you installed the
      SDK under a system path like /opt/android-sdk, either chown it or use a
      per-user SDK (recommended):  SDK_ROOT=\$HOME/Android/Sdk ./build-user.sh setup-sdk
EOF
}

# Resolve an SDK dir that is actually writable by the current user.
resolve_sdk_dest() {
    local dest="${1:-$HOME/Android/Sdk}"
    # Walk up to the nearest existing ancestor and test writability there.
    local probe="$dest"
    while [[ ! -d "$probe" && "$probe" != "/" ]]; do probe="$(dirname "$probe")"; done
    if [[ ! -w "$probe" ]]; then
        warn "'$dest' is not writable by $(id -un) (owned by $(stat -c '%U' "$probe" 2>/dev/null || echo '?'))."
        warn "Falling back to $HOME/Android/Sdk instead of failing."
        dest="$HOME/Android/Sdk"
    fi
    echo "$dest"
}

setup_sdk() {
    local dest
    dest="$(resolve_sdk_dest "${SDK_ROOT:-$SDK}")"
    mkdir -p "$dest/cmdline-tools" || die "Cannot create $dest/cmdline-tools. Fix ownership (sudo chown -R \$USER '$dest') or pass SDK_ROOT=<writable-path>."
    if [[ ! -x "$dest/cmdline-tools/latest/bin/sdkmanager" ]]; then
        info "Downloading Android command-line tools..."
        local zip="$dest/cmdline-tools.zip"
        curl -fsSL -o "$zip" \
            "https://dl.google.com/android/repository/commandlinetools-linux-11076708_latest.zip"
        unzip -qo "$zip" -d "$dest/cmdline-tools"
        mv "$dest/cmdline-tools/cmdline-tools" "$dest/cmdline-tools/latest"
        rm -f "$zip"
    fi
    info "Installing build-tools;$AAPT_VER and platforms;android-$TARGET_SDK into $dest ..."
    yes | "$dest/cmdline-tools/latest/bin/sdkmanager" --licenses >/dev/null 2>&1 || true
    "$dest/cmdline-tools/latest/bin/sdkmanager" --sdk_root="$dest" \
        "build-tools;$AAPT_VER" "platforms;android-$TARGET_SDK" "platform-tools"
    info "SDK ready at $dest"
    info "For the build step use:  ANDROID_HOME=$dest ./build-user.sh"
}

if [[ "${1:-build}" == "setup-sdk" ]]; then setup_sdk; exit 0; fi
if [[ "${1:-build}" == "clean" ]]; then rm -rf "$OUT" "$LIBS"; info "Cleaned."; exit 0; fi
[[ "${1:-build}" == "build" ]] || { usage; exit 1; }

# ------------------------------------------------------- package rewriting
rewrite_tree() {
    info "Rewriting sources to package $APP_PACKAGE -> $SRC_TREE ..."
    mkdir -p "$OUT"
    python3 "$REPO/tools/rewrite_package.py" "$APP_PACKAGE" "$SRC_TREE" \
        || die "Package rewrite failed. Is $APP_PACKAGE a valid applicationId?"
    [[ -f "$ROOT/AndroidManifest.xml" ]] || die "Rewritten tree missing AndroidManifest.xml"
}

# ---------------------------------------------------------------- toolchain
check_toolchain() {
    command -v java >/dev/null || die "Java not found. Install OpenJDK 17."
    JAVA_MAJOR=$(java -version 2>&1 | sed -n 's/.*version "\([0-9]*\).*/\1/p')
    [[ "${JAVA_MAJOR:-0}" -ge 17 ]] || die "Java 17+ required (found $JAVA_MAJOR)."
    command -v curl >/dev/null || die "curl not found."
    [[ -d "$SDK" ]] || die "Android SDK not found at $SDK. Set ANDROID_HOME or install cmdline-tools."
    AAPT="$SDK/build-tools/$AAPT_VER/aapt2"
    D8="$SDK/build-tools/$AAPT_VER/d8"
    ZIPALIGN="$SDK/build-tools/$AAPT_VER/zipalign"
    APKSIGNER="$SDK/build-tools/$AAPT_VER/apksigner"
    for t in "$AAPT" "$D8" "$ZIPALIGN" "$APKSIGNER"; do
        [[ -x "$t" ]] || die "$t missing. Run: sdkmanager \"build-tools;$AAPT_VER\""
    done
    PLATFORM="$SDK/platforms"
    # pick highest android-XX >= MIN_SDK for compiling against real framework
    FRAMEWORK_JAR=""
    for d in $(ls -1 "$PLATFORM" 2>/dev/null | grep -E '^android-[0-9]+$' | sort -V -r); do
        n=${d#android-}
        if [[ $n -ge $MIN_SDK && -f "$PLATFORM/$d/android.jar" ]]; then
            FRAMEWORK_JAR="$PLATFORM/$d/android.jar"; break
        fi
    done
    [[ -n "$FRAMEWORK_JAR" ]] || die "No SDK platform >= android-$MIN_SDK. Run: sdkmanager \"platforms;android-$TARGET_SDK\""
    info "Toolchain OK (java $JAVA_MAJOR, aapt2 $AAPT_VER, framework: $(basename "$FRAMEWORK_JAR"))"
}

# ------------------------------------------------------------- dependencies
fetch_deps() {
    mkdir -p "$LIBS"
    # group:name:version -> artifact filename
    local deps=(
        "androidx.annotation:annotation:1.7.1"
        "androidx.appcompat:appcompat:1.6.1"
        "androidx.cardview:cardview:1.0.0"
        "androidx.collection:collection:1.4.3"
        "androidx.coordinatorlayout:coordinatorlayout:1.2.0"
        "androidx.dynamicanimation:dynamicanimation:1.0.0"
        "androidx.exifinterface:exifinterface:1.3.7"
        "androidx.fragment:fragment:1.6.2"
        "androidx.localbroadcastmanager:localbroadcastmanager:1.1.0"
        "androidx.preference:preference:1.2.1"
        "androidx.recyclerview:recyclerview:1.3.2"
        "com.google.android.material:material:1.11.0"
        "com.google.dagger:dagger:2.50"
        "com.google.dagger:dagger-compiler:2.50"
        "com.google.devtools.ksp:ksp-api:1.9.22-1.0.17"
        "com.squareup:javapoet:1.13.0"
        "com.google.auto.value:auto-value-annotations:1.10.4"
        "com.google.auto.value:auto-value:1.10.4"
        "com.github.bumptech.glide:glide:4.16.0"
        "com.github.bumptech.glide:annotations:4.16.0"
        "com.github.bumptech.glide:compiler:4.16.0"
        "com.github.bumptech.glide:disklrucache:4.16.0"
        "com.github.bumptech.glide:gifdecoder:4.16.0"
        "com.googlecode.libphonenumber:libphonenumber:8.13.30"
        "com.google.protobuf:protobuf-javalite:3.25.1"
        "com.google.guava:guava:33.0.0-android"
        "com.google.code.findbugs:jsr305:3.0.2"
        "javax.inject:javax.inject:1"
        "com.google.errorprone:error_prone_annotations:2.24.1"
        "org.apache.commons:commons-compress:1.26.0"
        "com.android.volley:volley:1.2.1"
        "com.google.auto.service:auto-service-annotations:1.1.1"
        "com.google.auto.service:auto-service:1.1.1"
        "com.google.auto:auto-common:1.2.2"
    )
    info "Fetching Maven dependencies (cached in $LIBS)..."
    for spec in "${deps[@]}"; do
        IFS=: read -r g a v <<<"$spec"
        jar="$a-$v.jar"
        url="https://repo1.maven.org/maven2/${g//.//}/$a/$v/$jar"
        if [[ ! -f "$LIBS/$jar" ]]; then
            curl -fsSL --retry 3 -o "$LIBS/$jar.tmp" "$url" \
                && mv "$LIBS/$jar.tmp" "$LIBS/$jar" \
                || { rm -f "$LIBS/$jar.tmp"; warn "FAILED: $url (skipping — some features may not compile)"; }
        fi
    done
    # AOSP-local prebuilts referenced by Android.bp
    cp -f "$REPO"/prebuilts/*.jar "$LIBS/" 2>/dev/null || true
    # LineageOS hidden API lib (org.lineageos.lib.phone)
    if [[ ! -f "$LIBS/lineage-lib-phone.jar" ]]; then
        curl -fsSL -o "$LIBS/lineage-lib-phone.jar" \
            "https://gitlab.com/LineageOS/android_frameworks_lineage/-/raw/lineage-23.1/lib/LineageLibPhone.jar" \
            || warn "Could not fetch LineageOS lib phone jar (optional)."
    fi
    # Hidden-API stub jar for com.android.internal.* symbols
    if [[ ! -f "$LIBS/platform-stub.jar" ]]; then
        curl -fsSL --retry 3 -o "$LIBS/platform-stub.jar" "$STUB_URL" \
            || warn "Could not fetch hidden-API stub jar; internal API refs may fail to compile."
    fi
}

# ------------------------------------------------------- bp parsing helpers
bp_list() { # $1=key [$2=strip-prefix]
    if [[ $# -ge 2 ]]; then
        python3 "$REPO/tools/bp_list.py" "$ROOT/Android.bp" "$1" --strip "$2"
    else
        python3 "$REPO/tools/bp_list.py" "$ROOT/Android.bp" "$1"
    fi
}

# ------------------------------------------------------------ resources/R
gen_resources() {
    local merged="$BUILD/res-merged"
    local rjavadir="$BUILD/gen-r"
    rm -rf "$merged" "$rjavadir"; mkdir -p "$merged" "$rjavadir"

    # merge all resource_dirs into one overlay tree (later dirs override earlier)
    local resdirs
    mapfile -t resdirs < <(bp_list resource_dirs)
    [[ ${#resdirs[@]} -gt 0 ]] || die "Could not parse resource_dirs from Android.bp"
    python3 "$REPO/tools/merge_res.py" "$ROOT" "$merged" "${resdirs[@]}"

    local pkgs
    mapfile -t pkgs < <(bp_list aaptflags "--extra-packages ")
    [[ ${#pkgs[@]} -gt 0 ]] || die "Could not parse --extra-packages from Android.bp"
    info "Generating R.java for ${#pkgs[@]} extra packages + main package..."

    # AAPT2 does not support --extra-packages, so we build one synthetic
    # manifest per package and let `aapt2 link -m -M` emit its R.java.
    local main_pkg
    main_pkg=$(sed -n 's/.*package="\([^"]*\)".*/\1/p' "$ROOT/AndroidManifest.xml" | head -1)

    # compile each res dir separately (Soong-style) so duplicate file names
    # across dirs don't collide; later dirs still win at link time.
    local flatargs=() f i=0
    for d in "${resdirs[@]}"; do
        [[ -d "$ROOT/$d" ]] || continue
        f="$BUILD/flat-$(printf '%03d' "$i")-$(basename "$(dirname "$d")").flat"
        "$AAPT" compile --dir "$ROOT/$d" -o "$f" >/dev/null
        flatargs+=(-R "$f"); i=$((i+1))
    done
    info "Compiled $i resource dirs with aapt2."

    local ok=0 fail=0
    for pkg in "$main_pkg" "${pkgs[@]}"; do
        local rtmp="$BUILD/rlink-$pkg"
        mkdir -p "$rtmp"
        cat > "$rtmp/AndroidManifest.xml" <<EOF
<?xml version="1.0" encoding="utf-8"?>
<manifest xmlns:android="http://schemas.android.com/apk/res/android"
    package="$pkg" />
EOF
        if "$AAPT" link \
            -o "$rtmp/out.apk" \
            -I "$FRAMEWORK_JAR" \
            --manifest "$rtmp/AndroidManifest.xml" \
            "${flatargs[@]}" \
            --auto-add-overlay \
            -m -M "$rtmp" >/dev/null 2>&1; then
            local src="$rtmp/$(echo "$pkg" | tr '.' '/')"
            if [[ -f "$src/R.java" ]]; then
                mkdir -p "$rjavadir/$(echo "$pkg" | tr '.' '/')"
                cp "$src/R.java" "$rjavadir/$(echo "$pkg" | tr '.' '/')/R.java"
                ok=$((ok+1))
            else
                warn "R.java not generated for $pkg"; fail=$((fail+1))
            fi
        else
            warn "aapt2 link failed for $pkg"; fail=$((fail+1))
        fi
        rm -rf "$rtmp"
    done
    info "R.java generated for $ok packages ($fail failed)."

    # final APK resource payload: real manifest + all extra-packages via aapt1
    # fallback note: AAPT2 can't carry extra packages in one link; the dex
    # contains all R classes, and non-final R fields are inlined by javac,
    # so a single-package link is sufficient for the APK itself.
    "$AAPT" link \
        -o "$BUILD/resources.apk" \
        -I "$FRAMEWORK_JAR" \
        --manifest "$ROOT/AndroidManifest.xml" \
        "${flatargs[@]}" \
        --auto-add-overlay \
        --min-sdk-version "$MIN_SDK" \
        --target-sdk-version "$TARGET_SDK" \
        >/dev/null
    info "Resource linking OK."
}

# ------------------------------------------------------------------ compile
compile_java() {
    local classes="$BUILD/classes"
    rm -rf "$classes"; mkdir -p "$classes"
    local cp jars=()
    cp=$(find "$LIBS" -name '*.jar' | paste -sd:)
    local srcs="$BUILD/sources.txt"
    find "$ROOT/java" -name '*.java' ! -path '*/rootcomponentgenerator/*' > "$srcs"
    find "$BUILD/gen-r" -name 'R.java' >> "$srcs"

    # annotation processor path (dagger compiler etc.)
    local apt_cp="$cp"
    info "Compiling $(wc -l < "$srcs") java files (this takes a few minutes)..."
    javac -nowarn -encoding UTF-8 \
        -source 17 -target 17 \
        -proc:full \
        -processorpath "$apt_cp" \
        -classpath "$cp:$FRAMEWORK_JAR" \
        -d "$classes" \
        @"$srcs" 2>"$BUILD/javac.log" || {
            warn "javac reported errors — see $BUILD/javac.log (last 40 lines):"
            tail -40 "$BUILD/javac.log" >&2
            die "Compilation failed."
        }
    grep -c "^" "$BUILD/javac.log" >/dev/null || true
    info "Java compilation done."
}

# --------------------------------------------------------------------- dex
make_dex() {
    info "Running D8..."
    rm -rf "$BUILD/dex"; mkdir -p "$BUILD/dex"
    local d8args=()
    while IFS= read -r j; do d8args+=(--input "$j"); done \
        < <(find "$LIBS" -name '*.jar' ! -name '*-sources.jar' ! -name 'platform-stub.jar')
    # shellcheck disable=SC2086
    "$D8" --release --min-api "$MIN_SDK" --lib "$FRAMEWORK_JAR" \
        --classpath "$(find "$LIBS" -name '*.jar' | paste -sd:)" \
        --output "$BUILD/dex" \
        "${d8args[@]}" \
        $(find "$BUILD/classes" -name '*.class') 2>"$BUILD/d8.log" || {
            tail -20 "$BUILD/d8.log" >&2; die "D8 failed."; }
}

# ------------------------------------------------------------------- pack
package_apk() {
    info "Packaging APK..."
    local staged="$BUILD/stage"
    rm -rf "$staged"; mkdir -p "$staged"
    cd "$staged"
    cp "$BUILD/resources.apk" base.apk
    unzip -qo base.apk -d unpacked
    cp "$BUILD"/dex/*.dex unpacked/
    (cd unpacked && zip -qrX ../unaligned.apk .)
    cd "$REPO"
    "$ZIPALIGN" -f 4 "$staged/unaligned.apk" "$staged/aligned.apk"

    # debug keystore
    local ks="$OUT/debug.keystore"
    if [[ ! -f "$ks" ]]; then
        keytool -genkeypair -v -keystore "$ks" -storepass "$APKSIGNER_PASS" \
            -keypass "$APKSIGNER_PASS" -alias androiddebugkey \
            -keyalg RSA -keysize 2048 -validity 10000 \
            -dname "CN=Android Debug,O=Android,C=US" >/dev/null 2>&1
    fi
    "$APKSIGNER" sign --ks "$ks" --ks-key-alias androiddebugkey \
        --ks-pass pass:"$APKSIGNER_PASS" --key-pass pass:"$APKSIGNER_PASS" \
        --out "$OUT/$APK_NAME" "$BUILD/stage/aligned.apk"
    "$APKSIGNER" verify "$OUT/$APK_NAME"
    info "APK signed & verified."
}

# -------------------------------------------------------------------- main
mkdir -p "$OUT"
rewrite_tree
check_toolchain
fetch_deps
gen_resources
compile_java
make_dex
package_apk

cat > "$OUT/NOTES.md" <<'EOF'
# Dialer user-app build notes
- Output: out/AxionDialer.apk (debug-signed, installed as a normal user app).
- Package renamed to com.axion.dialer (tree generated under out/pkg-com.axion.dialer
  by tools/rewrite_package.py) so it coexists with the system dialer.
- `dialer-rootcomponentprocessor` (AOSP Soong java_plugin) is excluded from
  compilation; code paths relying on generated root components fall back to
  their no-op defaults. If you hit injection crashes at startup, rebuild via
  the full AOSP tree (`m Dialer`) instead.
- certificate: "shared" in Android.bp means the product build uses the
  platform shared key; this script uses a local debug key. To match a device
  signature, set OS_TARGET_SIGNAPK-style keys or re-sign with the platform
  shared key: apksigner sign --ks platform.pk8/x509 converted pair.
EOF

echo
info "Done → $OUT/$APK_NAME"
ls -lh "$OUT/$APK_NAME"
echo "Install: adb install -r \"$OUT/$APK_NAME\""

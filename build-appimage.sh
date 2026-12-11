#!/usr/bin/env bash
#
# build-appimage.sh -- build a self-contained AppImage of Universal Pokemon
# Randomizer ZX.
#
# The AppImage bundles its own Java runtime (built with jlink), so it runs on
# any Linux system without needing a JDK/JRE installed there.
#
# WHAT IT DOES
#   1. Downloads a Temurin JDK (cached in build/jdk) -- used to compile and to
#      jlink the bundled runtime. Nothing is installed on your system.
#   2. Downloads Apache Ant + IntelliJ's GUI-Designer form compiler (javac2)
#      (cached in build/). The GUI is built from .form files that plain javac
#      ignores; javac2 compiles them into the classes exactly like IntelliJ.
#   3. Compiles src/ into PokeRandoZX.jar (including all resources).
#   4. jlink's a minimal Java runtime into the AppDir.
#   5. Assembles the AppDir (jar + runtime + AppRun + .desktop + icon) and
#      packages it with appimagetool (cached in build/).
#
# REQUIREMENTS
#   - curl or wget, and tar (the JDK and Ant come from the downloads).
#   - `file` and `mksquashfs` for the final packaging step; if either is
#     missing the script stops before packaging and says so.
#
# USAGE
#   ./build-appimage.sh            # build the AppImage into build/
#   ./build-appimage.sh --clean    # wipe build/ first, then build
#   ./build-appimage.sh --help
#
set -euo pipefail

# ---------------------------------------------------------------------------
# Configuration
# ---------------------------------------------------------------------------
APP_ID="pokerandozx"                 # desktop/icon id (lowercase, no spaces)
APP_NAME="Universal Pokemon Randomizer ZX"
JAR_NAME="PokeRandoZX.jar"
MAIN_CLASS="com.dabomstew.pkrandom.newgui.NewRandomizerGUI"
JVM_ARGS="-Xmx4608M"                 # same heap the launcher uses (3DS games)
JAVA_FEATURE=17                      # Temurin feature release to download
LAUNCHER_ARG="please-use-the-launcher"
IJ_VER="242.20224.432"               # IntelliJ 2024.2 GUI-Designer form compiler (javac2)
ANT_VER="1.10.15"                    # Apache Ant, which hosts the javac2 task

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BUILD="$ROOT/build"
SRC="$ROOT/src"
JDK_DIR="$BUILD/jdk"
ANT_DIR="$BUILD/ant"
LIBS_DIR="$BUILD/libs"
CLASSES_DIR="$BUILD/classes"
RUNTIME_DIR="$BUILD/runtime"
APPDIR="$BUILD/$APP_ID.AppDir"
APPIMAGE="$BUILD/$APP_ID.AppImage"
APPIMAGETOOL="$BUILD/appimagetool.AppImage"

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
log()  { printf '\033[1m==>\033[0m %s\n' "$*"; }
die()  { printf '\033[1;31mERROR:\033[0m %s\n' "$*" >&2; exit 1; }
have() { command -v "$1" >/dev/null 2>&1; }

download() { # download <url> <dest>
  local url="$1" dest="$2"
  if have curl; then
    # Retry generously: a build fetches several large files and one transient
    # connection reset should not fail the run. --retry-all-errors (curl>=7.71)
    # also covers connection/DNS blips, not just HTTP 5xx + timeouts; skip it on
    # older curl so the option is never unknown.
    local retry_opts=(--retry 6 --retry-delay 3)
    if curl --help all 2>/dev/null | grep -q -- --retry-all-errors; then
      retry_opts+=(--retry-all-errors)
    fi
    curl -fL "${retry_opts[@]}" --connect-timeout 30 --max-time 1800 --progress-bar "$url" -o "$dest"
  elif have wget; then
    wget -O "$dest" "$url"
  else
    die "need curl or wget to download $url"
  fi
}

usage() { awk 'NR==1 { next } /^#/ { sub(/^# ?/, ""); print; next } { exit }' "${BASH_SOURCE[0]}"; }

# ---------------------------------------------------------------------------
# Args
# ---------------------------------------------------------------------------
CLEAN=0
for arg in "$@"; do
  case "$arg" in
    --clean) CLEAN=1 ;;
    -h|--help) usage; exit 0 ;;
    *) die "unknown option: $arg (try --help)" ;;
  esac
done

# ---------------------------------------------------------------------------
# 0. Pre-flight: architecture + packaging dependencies
# ---------------------------------------------------------------------------
ARCH="$(uname -m)"
case "$ARCH" in
  x86_64)  ADOPTIUM_ARCH="x64";    APPIMAGETOOL_ARCH="x86_64" ;;
  aarch64) ADOPTIUM_ARCH="aarch64"; APPIMAGETOOL_ARCH="aarch64" ;;
  *) die "unsupported architecture: $ARCH (only x86_64 and aarch64)" ;;
esac

if [ "$CLEAN" = 1 ]; then
  log "Cleaning $BUILD"
  rm -rf "$BUILD"
fi
mkdir -p "$BUILD"

# appimagetool needs these at packaging time. Check early so you don't waste a
# full compile only to fail at the last step.
MISSING=()
have file       || MISSING+=("file")
have mksquashfs || MISSING+=("mksquashfs")
if [ "${#MISSING[@]}" -gt 0 ]; then
  printf '\033[1;33mWARNING:\033[0m missing packaging tool(s): %s\n' "${MISSING[*]}" >&2
  printf 'The compile will still run, but AppImage packaging needs them.\n' >&2
  printf 'Install them with your package manager (mksquashfs is in the "squashfs-tools" package).\n' >&2
fi

# ---------------------------------------------------------------------------
# 1. JDK (download + cache)
# ---------------------------------------------------------------------------
if [ ! -x "$JDK_DIR/bin/javac" ]; then
  log "Downloading Temurin JDK $JAVA_FEATURE ($ARCH) ..."
  # Adoptium "binary" endpoint 307-redirects straight to the latest tarball for
  # this feature/arch, so no JSON parsing is needed.
  JDK_URL="https://api.adoptium.net/v3/binary/latest/$JAVA_FEATURE/ga/linux/$ADOPTIUM_ARCH/jdk/hotspot/normal/eclipse"
  TMP_TGZ="$BUILD/jdk-download.tar.gz"
  download "$JDK_URL" "$TMP_TGZ"
  rm -rf "$JDK_DIR" && mkdir -p "$JDK_DIR"
  tar -xzf "$TMP_TGZ" -C "$JDK_DIR" --strip-components=1
  rm -f "$TMP_TGZ"
fi
JAR="$JDK_DIR/bin/jar"
JLINK="$JDK_DIR/bin/jlink"
log "Using JDK: $("$JDK_DIR/bin/java" -version 2>&1 | head -1)"

# Apache Ant hosts IntelliJ's javac2 form-compiler task; the jars below are its
# dependencies. Both are cached under build/ and nothing is installed system-wide.
if [ ! -x "$ANT_DIR/bin/ant" ]; then
  log "Downloading Apache Ant $ANT_VER ..."
  TMP_TGZ="$BUILD/ant-download.tar.gz"
  download "https://archive.apache.org/dist/ant/binaries/apache-ant-$ANT_VER-bin.tar.gz" "$TMP_TGZ"
  rm -rf "$ANT_DIR" && mkdir -p "$ANT_DIR"
  tar -xzf "$TMP_TGZ" -C "$ANT_DIR" --strip-components=1
  rm -f "$TMP_TGZ"
fi

# IntelliJ GUI-Designer form compiler (javac2) and what it needs: JDOM to parse
# the .form XML, ASM for bytecode instrumentation, and the forms-rt runtime that
# gets bundled into the final jar.
IJ_REL="https://www.jetbrains.com/intellij-repository/releases"
IJ_DEPS="https://cache-redirector.jetbrains.com/intellij-dependencies"
MAVEN_CENTRAL="https://repo1.maven.org/maven2"
mkdir -p "$LIBS_DIR"
FORM_COMPILER_JARS=(
  "java-compiler-ant-tasks-$IJ_VER.jar|$IJ_REL/com/jetbrains/intellij/java/java-compiler-ant-tasks/$IJ_VER/java-compiler-ant-tasks-$IJ_VER.jar"
  "java-gui-forms-compiler-$IJ_VER.jar|$IJ_REL/com/jetbrains/intellij/java/java-gui-forms-compiler/$IJ_VER/java-gui-forms-compiler-$IJ_VER.jar"
  "java-gui-forms-rt-$IJ_VER.jar|$IJ_REL/com/jetbrains/intellij/java/java-gui-forms-rt/$IJ_VER/java-gui-forms-rt-$IJ_VER.jar"
  "java-compiler-instrumentation-util-$IJ_VER.jar|$IJ_REL/com/jetbrains/intellij/java/java-compiler-instrumentation-util/$IJ_VER/java-compiler-instrumentation-util-$IJ_VER.jar"
  "java-compiler-instrumentation-util-java8-$IJ_VER.jar|$IJ_REL/com/jetbrains/intellij/java/java-compiler-instrumentation-util-java8/$IJ_VER/java-compiler-instrumentation-util-java8-$IJ_VER.jar"
  "util-jdom-$IJ_VER.jar|$IJ_REL/com/jetbrains/intellij/platform/util-jdom/$IJ_VER/util-jdom-$IJ_VER.jar"
  "asm-all-9.6.1.jar|$IJ_DEPS/org/jetbrains/intellij/deps/asm-all/9.6.1/asm-all-9.6.1.jar"
  "forms-1.1-preview.jar|$MAVEN_CENTRAL/com/jgoodies/forms/1.1-preview/forms-1.1-preview.jar"
  "annotations-24.0.0.jar|$MAVEN_CENTRAL/org/jetbrains/annotations/24.0.0/annotations-24.0.0.jar"
)
for spec in "${FORM_COMPILER_JARS[@]}"; do
  jar_name="${spec%%|*}"
  jar_url="${spec#*|}"
  if [ ! -f "$LIBS_DIR/$jar_name" ]; then
    log "Downloading form-compiler dependency: $jar_name"
    download "$jar_url" "$LIBS_DIR/$jar_name"
  fi
done

# ---------------------------------------------------------------------------
# 2. Compile + bundle resources + jar
# ---------------------------------------------------------------------------
# The GUI is built from IntelliJ GUI-Designer .form files. Plain javac ignores
# them, leaving form-bound components (versionLabel, ...) null and the app
# crashes with a NullPointerException. javac2 -- IntelliJ's form compiler, run
# through Ant -- compiles the .form files into the classes, exactly like IntelliJ.
log "Compiling source from src/ with javac2 (IntelliJ form compiler) ..."
rm -rf "$CLASSES_DIR" && mkdir -p "$CLASSES_DIR"

cat > "$BUILD/build.xml" <<'XMLEOF'
<?xml version="1.0" encoding="UTF-8"?>
<project name="pokerandozx" default="compile" basedir=".">
  <target name="compile">
    <mkdir dir="${classes.dir}"/>
    <taskdef name="javac2" classname="com.intellij.ant.Javac2">
      <classpath>
        <fileset dir="${libs.dir}" includes="*.jar"/>
      </classpath>
    </taskdef>
    <javac2 destdir="${classes.dir}" includeantruntime="false"
            encoding="UTF-8" debug="true" release="8">
      <src path="${src.dir}"/>
      <classpath>
        <fileset dir="${libs.dir}" includes="java-gui-forms-rt-*.jar"/>
      </classpath>
    </javac2>
  </target>
</project>
XMLEOF

JAVA_HOME="$JDK_DIR" "$ANT_DIR/bin/ant" -f "$BUILD/build.xml" \
  -Dsrc.dir="$SRC" -Dclasses.dir="$CLASSES_DIR" -Dlibs.dir="$LIBS_DIR" compile

# Bundle the GUI-Designer runtime (com.intellij.uiDesigner.core.*) so the jar is
# self-contained, matching the official build.
log "Bundling GUI-Designer runtime into the classes ..."
( cd "$CLASSES_DIR" && "$JAR" --extract --file "$LIBS_DIR/java-gui-forms-rt-$IJ_VER.jar" )

# Bundle every non-.java / non-.form resource at its package path (matches the
# official jar; .form files are IDE design-time only and are excluded).
log "Bundling resources ..."
( cd "$SRC" && find . -type f ! -name '*.java' ! -name '*.form' -print0 | \
  while IFS= read -r -d '' f; do
    mkdir -p "$CLASSES_DIR/$(dirname "$f")"
    cp "$f" "$CLASSES_DIR/$f"
  done )

log "Creating $JAR_NAME ..."
printf 'Manifest-Version: 1.0\nMain-Class: %s\n' "$MAIN_CLASS" > "$BUILD/manifest.txt"
"$JAR" --create --file "$BUILD/$JAR_NAME" --manifest "$BUILD/manifest.txt" -C "$CLASSES_DIR" .

# ---------------------------------------------------------------------------
# 3. jlink runtime
# ---------------------------------------------------------------------------
log "Building bundled Java runtime (jlink) ..."
rm -rf "$RUNTIME_DIR"
# java.se alone omits modules this app needs at runtime -- most importantly
# jdk.crypto.ec (elliptic-curve crypto): without it, TLS handshakes (e.g. the
# GitHub "latest version" check) fail with handshake_failure. The rest round the
# runtime out so it behaves like a full JRE for a desktop app (charsets, locale
# data, DNS, GSS-API, sun.misc.Unsafe).
JLINK_OPTS=(--add-modules "java.se,jdk.crypto.ec,jdk.charsets,jdk.localedata,jdk.naming.dns,jdk.security.jgss,jdk.unsupported"
            --output "$RUNTIME_DIR" --no-header-files --no-man-pages)
# --strip-debug shrinks the runtime but needs objcopy (binutils); skip if absent.
if have objcopy; then JLINK_OPTS+=(--strip-debug); fi
"$JLINK" "${JLINK_OPTS[@]}"
[ -f "$RUNTIME_DIR/lib/libawt_xawt.so" ] || \
  die "jlink runtime is missing libawt_xawt.so (headful AWT) -- something is wrong"

# ---------------------------------------------------------------------------
# 4. Icon (generate a Pokéball with stdlib python; fall back to the jar's icon)
# ---------------------------------------------------------------------------
ICON="$BUILD/$APP_ID.png"
if have python3; then
  log "Generating app icon ..."
  python3 - "$ICON" <<'PYEOF'
import struct, zlib, sys, math
size = 256
cx = cy = size / 2.0
R = size * 0.47
band = size * 0.045
btn_out = size * 0.11
btn_in = size * 0.07
outline = size * 0.012
def chunk(tag, data):
    c = tag + data
    return struct.pack(">I", len(data)) + c + struct.pack(">I", zlib.crc32(c) & 0xFFFFFFFF)
rows = []
for y in range(size):
    row = bytearray()
    for x in range(size):
        dx, dy = x - cx + 0.5, y - cy + 0.5
        d = math.hypot(dx, dy)
        if d > R:                       px = (0,0,0,0)
        elif d > R - outline:           px = (20,20,20,255)
        elif d < btn_in:                px = (250,250,250,255)
        elif d < btn_out:               px = (20,20,20,255)
        elif abs(dy) < band:            px = (20,20,20,255)
        elif dy < 0:                    px = (225,40,40,255)
        else:                           px = (250,250,250,255)
        row += bytes(px)
    rows.append(bytes(row))
raw = b"".join(b"\x00" + r for r in rows)
ihdr = struct.pack(">IIBBBBB", size, size, 8, 6, 0, 0, 0)
png = (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr)
       + chunk(b"IDAT", zlib.compress(raw, 9)) + chunk(b"IEND", b""))
open(sys.argv[1], "wb").write(png)
PYEOF
else
  log "python3 not found; extracting placeholder icon from the jar"
  have unzip || die "need python3 or unzip to provide an icon"
  unzip -p "$BUILD/$JAR_NAME" com/dabomstew/pkrandom/newgui/emptyIcon.png > "$ICON"
fi

# ---------------------------------------------------------------------------
# 5. Assemble the AppDir
# ---------------------------------------------------------------------------
log "Assembling AppDir ..."
rm -rf "$APPDIR"
LIBDIR="$APPDIR/usr/lib/pkrandom"
BINDIR="$APPDIR/usr/bin"
mkdir -p "$LIBDIR" "$BINDIR"

cp "$BUILD/$JAR_NAME" "$LIBDIR/$JAR_NAME"
cp -a "$RUNTIME_DIR" "$LIBDIR/runtime"

# Real launcher lives in usr/bin (referenced by the .desktop Exec=). It sets up
# a writable user-data directory (the AppImage mount is read-only) and HiDPI
# UI scaling, then hands off to the bundled runtime.
cat > "$BINDIR/pkrandom" <<EOF
#!/bin/bash
here="\$(dirname "\$(readlink -f "\$0")")"

# The AppImage mount is read-only, so user data (config.ini, settings/, custom
# names, randomized/saved ROMs, temp files) goes to a writable XDG data dir.
# The app reads pkrandom.rootPath for this (see SysConstants.getRootPath()).
data_dir="\${XDG_DATA_HOME:-\$HOME/.local/share}/pokerandozx"
mkdir -p "\$data_dir" 2>/dev/null || data_dir="\$HOME"

# HiDPI: Swing knows nothing about Wayland/XSETTINGS scaling, so the launcher
# works out the desktop scale itself and passes -Dsun.java2d.uiScale. Sources,
# in order: PKRANDOM_UI_SCALE (explicit), GDK_SCALE (>= 2), GNOME's
# scaling-factor gsettings (the X11 source), then mutter's DisplayConfig (the
# Wayland source -- there that gsettings key reads 0). Every auto-detected
# value is validated and the mutter query is timeout-guarded, so a failure can
# only mean launching unscaled -- never a broken launch. Set
# PKRANDOM_UI_SCALE_DEBUG=1 to print what each source reported.
dbg() {
    if [ -n "\${PKRANDOM_UI_SCALE_DEBUG:-}" ]; then
        echo "[pkrandom] hidpi: \$*" >&2
    fi
}
valid_scale() { # valid_scale <value> -- a usable scale: 2 <= value <= 8
    printf '%s' "\$1" | grep -qE '^[0-9]+(\.[0-9]+)?\$' || return 1
    [ "\${1%%.*}" -ge 2 ] 2>/dev/null && [ "\${1%%.*}" -le 8 ] 2>/dev/null
}
ui_scale=""
if [ -n "\${PKRANDOM_UI_SCALE:-}" ]; then
    ui_scale="\$PKRANDOM_UI_SCALE"
    dbg "override PKRANDOM_UI_SCALE=\$PKRANDOM_UI_SCALE"
elif valid_scale "\${GDK_SCALE:-}"; then
    ui_scale="\$GDK_SCALE"
    dbg "override GDK_SCALE=\$GDK_SCALE"
fi
if [ -z "\$ui_scale" ] && command -v gsettings >/dev/null 2>&1; then
    gsf="\$(gsettings get org.gnome.desktop.interface scaling-factor 2>/dev/null)"
    sf="\${gsf##* }"   # gsettings prints "uint32 2"; keep just the value
    dbg "gsettings scaling-factor='\$gsf'"
    if valid_scale "\$sf"; then ui_scale="\$sf"; dbg "using gsettings factor \$sf"; fi
fi
if [ -z "\$ui_scale" ]; then
    if command -v gdbus >/dev/null 2>&1; then
        mstate="\$(timeout 3 gdbus call --session --dest org.gnome.Mutter.DisplayConfig --object-path /org/gnome/Mutter/DisplayConfig --method org.gnome.Mutter.DisplayConfig.GetCurrentState 2>&1)"
        dbg "mutter GetCurrentState: \$(printf '%s' "\$mstate" | head -c 160)"
        # mutter's legacy-ui-scaling-factor: the integer scale it applies to
        # X11/XWayland clients. gdbus prints it as "<2>" or "<uint32 2>"; the
        # value is the last number in the property ("uint32" has digits too).
        msf="\$(printf '%s' "\$mstate" | grep -oE "legacy-ui-scaling-factor[^,})]*" | grep -oE "[0-9]+" | tail -1)"
        # Fallback if the property is absent: the first logical monitor's scale
        # (a double like 2.0), which is what that property is derived from.
        if ! valid_scale "\$msf"; then
            msf="\$(printf '%s' "\$mstate" | grep -oE '\[\(-?[0-9]+, -?[0-9]+, [0-9]+(\.[0-9]+)?' | head -1 | grep -oE '[0-9]+(\.[0-9]+)?\$')"
        fi
        dbg "mutter scale='\$msf'"
        if valid_scale "\$msf"; then ui_scale="\$msf"; dbg "using mutter scale \$msf"; fi
    else
        dbg "gdbus not found; cannot query mutter for the Wayland scale"
    fi
fi
scale_opts=()
if [ -n "\$ui_scale" ]; then
    case "\$ui_scale" in *.*) ;; *) ui_scale="\$ui_scale.0" ;; esac
    scale_opts=("-Dsun.java2d.uiScale=\$ui_scale")
fi
dbg "final: scale_opts='\${scale_opts[*]}'"

exec "\$here/../lib/pkrandom/runtime/bin/java" $JVM_ARGS "\${scale_opts[@]}" -Dpkrandom.rootPath="\$data_dir" -jar "\$here/../lib/pkrandom/$JAR_NAME" $LAUNCHER_ARG "\$@"
EOF
chmod +x "$BINDIR/pkrandom"

# AppRun is the AppImage entry point; delegate to the usr/bin launcher.
cat > "$APPDIR/AppRun" <<'EOF'
#!/bin/bash
here="$(dirname "$(readlink -f "$0")")"
exec "$here/usr/bin/pkrandom" "$@"
EOF
chmod +x "$APPDIR/AppRun"

# .desktop entry + icon at the AppDir root (appimagetool convention).
cat > "$APPDIR/$APP_ID.desktop" <<EOF
[Desktop Entry]
Type=Application
Name=$APP_NAME
Comment=Randomize your favorite Pokémon games
Exec=pkrandom
Icon=$APP_ID
Categories=Game;
Terminal=false
EOF
cp "$ICON" "$APPDIR/$APP_ID.png"

# ---------------------------------------------------------------------------
# 6. appimagetool (download + cache) and package
# ---------------------------------------------------------------------------
# If the packaging tools were missing at start-up, stop here (after the JDK is
# cached and the jar/runtime are built) with a clear message instead of a
# cryptic appimagetool error. On the next run everything is cached, so it goes
# straight through.
if [ "${#MISSING[@]}" -gt 0 ]; then
  die "cannot package the AppImage: missing ${MISSING[*]}.
Install them with your package manager (mksquashfs is in the 'squashfs-tools'
package) and re-run."
fi

if [ ! -f "$APPIMAGETOOL" ]; then
  log "Downloading appimagetool ..."
  download "https://github.com/AppImage/AppImageKit/releases/download/continuous/appimagetool-$APPIMAGETOOL_ARCH.AppImage" "$APPIMAGETOOL"
  chmod +x "$APPIMAGETOOL"
fi

log "Packaging AppImage ..."
rm -f "$APPIMAGE"
# appimagetool is itself an AppImage, so running it needs either a working FUSE
# mount or extraction. We always extract (--appimage-extract-and-run): it works
# everywhere — CI runners, containers and minimal systems included — without
# requiring libfuse. (Checking for /dev/fuse is not enough: the device can exist
# while libfuse.so.2 is missing, which is exactly what broke the CI build.)
"$APPIMAGETOOL" --appimage-extract-and-run "$APPDIR" "$APPIMAGE"

[ -f "$APPIMAGE" ] || die "appimagetool did not produce $APPIMAGE"
chmod +x "$APPIMAGE"

log "Done!"
log "AppImage: $APPIMAGE ($(du -h "$APPIMAGE" | cut -f1))"
log "Run it with:  ./$(basename "$APPIMAGE")"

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
#   2. Compiles src/ into PokeRandoZX.jar (including all resources).
#   3. jlink's a minimal Java runtime into the AppDir.
#   4. Assembles the AppDir (jar + runtime + AppRun + .desktop + icon) and
#      packages it with appimagetool (cached in build/).
#
# REQUIREMENTS
#   - curl or wget, and tar (javac/jlink come from the downloaded JDK).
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

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BUILD="$ROOT/build"
SRC="$ROOT/src"
JDK_DIR="$BUILD/jdk"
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
    curl -fL --retry 3 --connect-timeout 30 --max-time 1800 --progress-bar "$url" -o "$dest"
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
JAVAC="$JDK_DIR/bin/javac"
JAR="$JDK_DIR/bin/jar"
JLINK="$JDK_DIR/bin/jlink"
log "Using JDK: $("$JDK_DIR/bin/java" -version 2>&1 | head -1)"

# ---------------------------------------------------------------------------
# 2. Compile + bundle resources + jar
# ---------------------------------------------------------------------------
log "Compiling source from src/ ..."
rm -rf "$CLASSES_DIR" && mkdir -p "$CLASSES_DIR"
find "$SRC" -name '*.java' > "$BUILD/sources.txt"
"$JAVAC" --release 8 -encoding UTF-8 -nowarn -d "$CLASSES_DIR" @"$BUILD/sources.txt"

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
JLINK_OPTS=(--add-modules java.se --output "$RUNTIME_DIR" --no-header-files --no-man-pages)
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

# Real launcher lives in usr/bin (referenced by the .desktop Exec=).
cat > "$BINDIR/pkrandom" <<EOF
#!/bin/bash
here="\$(dirname "\$(readlink -f "\$0")")"
exec "\$here/../lib/pkrandom/runtime/bin/java" $JVM_ARGS -jar "\$here/../lib/pkrandom/$JAR_NAME" $LAUNCHER_ARG "\$@"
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

#!/bin/bash
#
# Installs Quorum Studio on Ubuntu 24.04 (x86-64).
#
# Quorum Studio has no official Linux release, but its Java code runs on Linux.
# This script assembles a Linux version from the official Windows release:
#   1. Studio's jars, libraries, templates and resources from the Windows installer
#   2. LWJGL's Linux native libraries (windowing, OpenGL, sound, file dialogs)
#   3. A Linux build of Quorum's game engine library (libGameEngineCPlugins.so),
#      compiled from the quorum-language source, with fixes for Linux
#   4. Studio's bundled fonts, linked where Quorum looks for fonts on Linux
#   5. A launcher (quorum-studio) and a desktop menu entry
#
# Usage:   bash install-quorum-studio-linux.sh
# Options (environment variables):
#   INSTALL_DIR   where to install       (default: ~/.local/share/quorum-studio)
#   QS_VERSION    Quorum Studio release  (default: 8.0.3)
#   QS_INSTALLER  path to an already downloaded Quorum-Studio-Windows.exe
#
# Re-running the script updates the installation. Your projects are not touched.

set -euo pipefail

QS_VERSION="${QS_VERSION:-8.0.3}"
LWJGL_VERSION="3.4.1"
INSTALL_DIR="${INSTALL_DIR:-$HOME/.local/share/quorum-studio}"
CACHE_DIR="${CACHE_DIR:-$HOME/.cache/quorum-studio-installer}"
BIN_DIR="$HOME/.local/bin"
JAVA_HOME_11="/usr/lib/jvm/java-11-openjdk-amd64"
# Source of the game engine native code (unchanged from Quorum's Mac sources).
NATIVE_SRC_URL="https://raw.githubusercontent.com/qorf/quorum-language/main/Plugins/GamePlugin/Native/Mac/GameEngineCPlugins/Source"

info()  { printf '\n\033[1m==> %s\033[0m\n' "$*"; }
fail()  { printf '\nError: %s\n' "$*" >&2; exit 1; }

if [ "$(id -u)" -eq 0 ]; then SUDO=""; else SUDO="sudo"; fi

[ "$(uname -s)" = "Linux" ] || fail "this script is for Linux."
[ "$(uname -m)" = "x86_64" ] || fail "only x86-64 is supported (found $(uname -m))."

info "Installing required packages (you may be asked for your password)"
$SUDO apt-get update -q
$SUDO apt-get install -y -q openjdk-11-jre p7zip-full unzip curl g++ pkg-config libfreetype-dev
[ -x "$JAVA_HOME_11/bin/java" ] || fail "Java 11 was not found at $JAVA_HOME_11."

mkdir -p "$CACHE_DIR" "$BIN_DIR"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# ---------------------------------------------------------------------------
info "Getting the Quorum Studio $QS_VERSION Windows release"
INSTALLER="${QS_INSTALLER:-$CACHE_DIR/Quorum-Studio-Windows-$QS_VERSION.exe}"
if [ ! -s "$INSTALLER" ]; then
    curl -fL --retry 3 -o "$INSTALLER.part" \
        "https://github.com/qorf/quorum-studio/releases/download/$QS_VERSION/Quorum-Studio-Windows.exe"
    mv "$INSTALLER.part" "$INSTALLER"
fi

info "Unpacking Quorum Studio"
7z x -y -o"$WORK/win" "$INSTALLER" > /dev/null
[ -f "$WORK/win/QuorumStudio.jar" ] || fail "QuorumStudio.jar was not found in the installer."
rm -rf "$INSTALL_DIR"
mkdir -p "$INSTALL_DIR"
# Everything except the Windows Java runtime and installer files.
(cd "$WORK/win" && tar --exclude='./Java' --exclude='./$PLUGINSDIR' \
    --exclude='*.exe' --exclude='Uninstall.exe.nsis' -cf - .) | tar -C "$INSTALL_DIR" -xf -
rm -rf "$WORK/win"

# ---------------------------------------------------------------------------
info "Getting LWJGL $LWJGL_VERSION Linux libraries"
LWJGL_ZIP="$CACHE_DIR/lwjgl-$LWJGL_VERSION.zip"
if [ ! -s "$LWJGL_ZIP" ]; then
    curl -fL --retry 3 -o "$LWJGL_ZIP.part" \
        "https://github.com/LWJGL/lwjgl3/releases/download/$LWJGL_VERSION/lwjgl-$LWJGL_VERSION-no-javadoc.zip"
    mv "$LWJGL_ZIP.part" "$LWJGL_ZIP"
fi
mkdir -p "$WORK/lwjgl" "$WORK/so"
unzip -q -o "$LWJGL_ZIP" '*natives-linux.jar' -d "$WORK/lwjgl"

RUN_DIR="$INSTALL_DIR/Library/Compiled/Run"   # copied into every compiled program
for module in "" assimp bgfx glfw nfd openal opengl opengles shaderc stb vma; do
    if [ -z "$module" ]; then
        src="$(find "$WORK/lwjgl" -name "lwjgl-natives-linux.jar" | head -1)"
        dst="lwjgl-$LWJGL_VERSION-natives-linux.jar"
    else
        src="$(find "$WORK/lwjgl" -name "lwjgl-$module-natives-linux.jar" | head -1)"
        dst="lwjgl-$module-$LWJGL_VERSION-natives-linux.jar"
    fi
    [ -n "$src" ] || fail "LWJGL module '$module' was not found in the LWJGL download."
    cp "$src" "$INSTALL_DIR/libraries/$dst"
    cp "$src" "$RUN_DIR/libraries/$dst"
    # Quorum points LWJGL at a jni folder, so the .so files go there too.
    unzip -q -o -j "$src" 'linux/x64/*.so' -d "$WORK/so" 2>/dev/null || true
done
[ -f "$WORK/so/liblwjgl.so" ] || fail "LWJGL's Linux libraries could not be extracted."
cp "$WORK/so/"*.so "$INSTALL_DIR/jni/"
cp "$WORK/so/"*.so "$RUN_DIR/jni/"

# ---------------------------------------------------------------------------
info "Building Quorum's game engine library for Linux"
SRC="$WORK/native"
mkdir -p "$SRC"
for f in BufferUtils.cpp BufferUtils.h FreeTypeStrategy.c FreeTypeStrategy.h Matrix4.cpp Matrix4.h \
         PixelMap.cpp PixelMap.h gdx2d.c gdx2d.h jpgd.cpp jpgd.h jpgd_c.cpp jpgd_c.h stb_image.h; do
    curl -fsSL --retry 3 -o "$SRC/$f" "$NATIVE_SRC_URL/$f"
done

# Fix 1: keep the library's globals private. Otherwise its global named "error"
# collides with glibc's error() function and the library crashes on Linux.
sed -i 's/^FT_Library library;$/static FT_Library library;/;
        s/^FT_Face \*face;$/static FT_Face *face;/;
        s/^FT_Error error;$/static FT_Error error;/' "$SRC/FreeTypeStrategy.c"
grep -q '^static FT_Error error;' "$SRC/FreeTypeStrategy.c" || fail "could not patch FreeTypeStrategy.c."

# Fix 2: two font functions Quorum Studio calls that are missing from the source.
cat >> "$SRC/FreeTypeStrategy.c" << 'EOF'

/*
 * Loads a glyph as a signed distance field (FreeType's standard 8-bit SDF format,
 * 128 at the glyph's edge). Used for bordered text. Fills in the data array like
 * LoadBitmap. FreeType older than 2.11 falls back to a normal anti-aliased bitmap.
 */
JNIEXPORT jobject JNICALL Java_plugins_quorum_Libraries_Game_Graphics_Fonts_FreeTypeStrategy_LoadSDFBitmap(JNIEnv * env, jobject jobj, jlongArray bitmapData, jchar sym, jlong faceHandle)
{
    FT_ULong symbol = sym;
    FT_Face *face = (FT_Face*)faceHandle;
    FT_GlyphSlot glyph = (*face)->glyph;

    error = FT_Load_Char(*face, symbol, FT_LOAD_DEFAULT);
    if (error)
        return NULL;

#if (FREETYPE_MAJOR > 2) || (FREETYPE_MAJOR == 2 && FREETYPE_MINOR >= 11)
    error = FT_Render_Glyph(glyph, FT_RENDER_MODE_SDF);
#else
    error = FT_Render_Glyph(glyph, FT_RENDER_MODE_NORMAL);
#endif
    if (error)
        return NULL;

    jlong* data = (jlong*)(*env)->GetPrimitiveArrayCritical(env, bitmapData, 0);
    data[0] = glyph->bitmap_left;
    data[1] = glyph->bitmap_top;
    data[2] = glyph->bitmap.rows;
    data[3] = glyph->bitmap.width;
    data[4] = glyph->advance.x;
    data[5] = glyph->advance.y;
    (*env)->ReleasePrimitiveArrayCritical(env, bitmapData, data, 0);

    int size = glyph->bitmap.pitch;
    if (size < 0)
        size = -size;
    size *= glyph->bitmap.rows;

    return (*env)->NewDirectByteBuffer(env, glyph->bitmap.buffer, size);
}

/* Returns the last FreeType error code recorded by this library (0 means none). */
JNIEXPORT jint JNICALL Java_plugins_quorum_Libraries_Game_Graphics_Fonts_FreeTypeStrategy_GetLastError(JNIEnv * env, jobject jobj)
{
    return (jint)error;
}
EOF

JNI_INC="$(dirname "$(readlink -f "$JAVA_HOME_11/bin/java")")/../include"
[ -f "$JNI_INC/jni.h" ] || { $SUDO apt-get install -y -q openjdk-11-jdk-headless; JNI_INC="$JAVA_HOME_11/include"; }
CFLAGS_COMMON="-O2 -fPIC -fvisibility=hidden -I$SRC -I$JNI_INC -I$JNI_INC/linux $(pkg-config --cflags freetype2)"
for f in "$SRC"/*.c;   do gcc -c $CFLAGS_COMMON -std=gnu99 -o "${f%.*}.o" "$f"; done
for f in "$SRC"/*.cpp; do g++ -c $CFLAGS_COMMON -o "${f%.*}.o" "$f"; done
g++ -shared -fPIC -fvisibility=hidden -o "$SRC/libGameEngineCPlugins.so" "$SRC"/*.o \
    $(pkg-config --libs freetype2) -lm -Wl,-z,noexecstack -Wl,--no-undefined
# The release ships a Mac binary under this name; replace every copy.
for d in "$INSTALL_DIR/jni" "$RUN_DIR/jni" "$INSTALL_DIR/Library/Standard/Native/Libraries.Game"; do
    cp "$SRC/libGameEngineCPlugins.so" "$d/libGameEngineCPlugins.so"
done

# ---------------------------------------------------------------------------
info "Making Studio's fonts visible to Quorum (you may be asked for your password)"
# On Linux, Quorum only looks for fonts directly inside /usr/share/fonts.
for f in "$INSTALL_DIR"/Resources/Fonts/*.ttf "$INSTALL_DIR"/Resources/Fonts/*.otf; do
    [ -e "$f" ] && $SUDO ln -sf "$f" "/usr/share/fonts/$(basename "$f")"
done

# ---------------------------------------------------------------------------
info "Creating the launcher"
cat > "$BIN_DIR/quorum-studio" << EOF
#!/bin/sh
# Launches Quorum Studio (Linux build assembled by install-quorum-studio-linux.sh).
cd "$INSTALL_DIR" || exit 1
# Use X11 (XWayland on a Wayland desktop): the graphics library is tested there.
unset WAYLAND_DISPLAY
# Programs that Studio runs use the first java on the PATH: make it Java 11.
export PATH="$JAVA_HOME_11/bin:\$PATH"
exec java -cp "QuorumStudio.jar:QuorumStandardLibrary.jar:QuorumStandardPlugins.jar:libraries/*" \\
    quorum.Libraries.Development.Main "\$@"
EOF
chmod +x "$BIN_DIR/quorum-studio"

mkdir -p "$HOME/.local/share/applications"
cat > "$HOME/.local/share/applications/quorum-studio.desktop" << EOF
[Desktop Entry]
Type=Application
Name=Quorum Studio
Comment=Development environment for the Quorum programming language
Exec=$BIN_DIR/quorum-studio
Terminal=false
Categories=Development;IDE;Education;
EOF

info "Done"
echo "Quorum Studio $QS_VERSION is installed in $INSTALL_DIR"
echo "Start it from your applications menu, or run:  quorum-studio"
case ":$PATH:" in *":$BIN_DIR:"*) ;; *) echo "(Open a new terminal first, or run $BIN_DIR/quorum-studio, since $BIN_DIR is not yet on your PATH.)";; esac

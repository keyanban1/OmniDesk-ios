#!/bin/bash

set -e;
set -x;

porting_root=$(pwd);
output_dir=$(cd "$output_dir" && pwd);
vncclient_source=$(cd "../external/" && pwd)/libvncserver;
jpeg_source=$(cd "../external/" && pwd)/libjpeg-turbo;

[[ -d "$vncclient_source" ]] || {
  echo "❌ ERROR: Cannot find libvncserver source at $vncclient_source";
  echo "- Please make sure you have executed 'git submodule update --init --recursive' before running this script.";
  exit 1;
}

[[ -d "$jpeg_source" ]] || {
  echo "❌ ERROR: Cannot find libjpeg-turbo source at $jpeg_source";
  echo "- Please clone https://github.com/libjpeg-turbo/libjpeg-turbo.git (tag 3.0.4) into external/libjpeg-turbo.";
  exit 1;
}

# Extract target and platform
# shellcheck disable=SC2154
target_name=$(echo "$target" | cut -d: -f1);
platform=$(echo "$target" | cut -d: -f2);

echo "Compiling target $target_name for libjpeg-turbo + vncclient (Release + Tight/JPEG) ..";
target_dir="$output_dir/$target_name";
[[ ! -d "$target_dir" ]] && mkdir -pv "$target_dir";
target_dir=$(cd "$target_dir" && pwd);

# 1. Build static libjpeg-turbo (Release + NEON SIMD on ARM64) for VNC Tight+JPEG acceleration
jpeg_build_dir="$jpeg_source/build-$platform";
jpeg_install_dir="$jpeg_source/install-$platform";
rm -rf "$jpeg_build_dir" "$jpeg_install_dir";
mkdir -pv "$jpeg_build_dir" "$jpeg_install_dir/lib" "$jpeg_install_dir/include";

cmake -S "$jpeg_source" -B "$jpeg_build_dir" \
  -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_TOOLCHAIN_FILE="$porting_root/../ios-cmake/ios.toolchain.cmake" \
  -DCMAKE_POLICY_VERSION_MINIMUM=3.5 \
  -DPLATFORM="$platform" \
  -DENABLE_SHARED=OFF \
  -DENABLE_STATIC=ON \
  -DWITH_TURBOJPEG=OFF \
  -DWITH_SIMD=ON \
  -DREQUIRE_SIMD=OFF;

# Build only the static library target (skip iOS CLI executables like cjpeg/djpeg)
cmake --build "$jpeg_build_dir" --target jpeg-static --parallel;

built_libjpeg=$(find "$jpeg_build_dir" -name "libjpeg.a" | head -n 1);
[[ -n "$built_libjpeg" && -s "$built_libjpeg" ]] || {
  echo "❌ ERROR: libjpeg.a was not produced under $jpeg_build_dir";
  exit 1;
}
cp -av "$built_libjpeg" "$jpeg_install_dir/lib/libjpeg.a";

for hdr in jpeglib.h jmorecfg.h jerror.h; do
  if [[ -f "$jpeg_source/$hdr" ]]; then
    cp -av "$jpeg_source/$hdr" "$jpeg_install_dir/include/";
  elif [[ -f "$jpeg_source/src/$hdr" ]]; then
    cp -av "$jpeg_source/src/$hdr" "$jpeg_install_dir/include/";
  fi
done
built_jconfig=$(find "$jpeg_build_dir" -name "jconfig.h" | head -n 1);
[[ -n "$built_jconfig" && -s "$built_jconfig" ]] || {
  echo "❌ ERROR: jconfig.h was not generated under $jpeg_build_dir";
  exit 1;
}
cp -av "$built_jconfig" "$jpeg_install_dir/include/";

[[ -s "$jpeg_install_dir/include/jpeglib.h" ]] || {
  echo "❌ ERROR: jpeglib.h was not staged at $jpeg_install_dir/include/jpeglib.h";
  exit 1;
}

# 2. Build static libvncclient 0.9.15 (Release + OpenSSL + Zlib + Tight/JPEG + Extended UTF-8 Clipboard)
cd "$vncclient_source" || exit;

[[ -d build ]] && rm -rfv build;
mkdir -pv build;
cd build || exit;

# Note: LibVNCServer 0.9.15 moved sources to src/ and headers to include/rfb/,
# and supports static builds natively via -DBUILD_SHARED_LIBS=OFF using upstream CMakeLists.txt.
tls_openssl_file=$(find "$vncclient_source" -path "*/libvncclient/tls_openssl.c" | head -n 1);
if [[ -n "$tls_openssl_file" && -f "$tls_openssl_file" ]]; then
python3 - "$tls_openssl_file" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
src = p.read_text()
marker = "/* scrcpy-mobile: OpenSSL 3.x compat */"
if marker not in src:
    compat = """/* scrcpy-mobile: OpenSSL 3.x compat */
#if OPENSSL_VERSION_NUMBER >= 0x10100000L
#ifndef CRYPTO_LOCK
#define CRYPTO_LOCK 1
#endif
#ifndef CRYPTO_num_locks
#define CRYPTO_num_locks() (1)
#endif
#ifndef CRYPTO_set_locking_callback
#define CRYPTO_set_locking_callback(f) ((void)(f))
#endif
#ifndef CRYPTO_set_id_callback
#define CRYPTO_set_id_callback(f) ((void)(f))
#endif
#ifndef CRYPTO_set_dynlock_create_callback
#define CRYPTO_set_dynlock_create_callback(f) ((void)(f))
#endif
#ifndef CRYPTO_set_dynlock_lock_callback
#define CRYPTO_set_dynlock_lock_callback(f) ((void)(f))
#endif
#ifndef CRYPTO_set_dynlock_destroy_callback
#define CRYPTO_set_dynlock_destroy_callback(f) ((void)(f))
#endif
#ifndef SSL_load_error_strings
#define SSL_load_error_strings() OPENSSL_init_ssl(OPENSSL_INIT_LOAD_SSL_STRINGS | OPENSSL_INIT_LOAD_CRYPTO_STRINGS, NULL)
#endif
#ifndef SSLeay_add_ssl_algorithms
#define SSLeay_add_ssl_algorithms() OPENSSL_init_ssl(0, NULL)
#endif
#ifndef SSLEAY_VERSION
#define SSLEAY_VERSION OPENSSL_VERSION
#endif
#ifndef SSLeay_version
#define SSLeay_version(t) OpenSSL_version(t)
#endif
#endif
"""
    anchor = "#include <openssl/err.h>"
    if anchor in src:
        p.write_text(src.replace(anchor, anchor + "\n" + compat, 1))
PY
fi

# OpenSSL 3.x no longer includes <openssl/bn.h> transitively from <openssl/dh.h>
crypto_openssl_file=$(find "$vncclient_source" -path "*/common/crypto_openssl.c" | head -n 1);
if [[ -n "$crypto_openssl_file" && -f "$crypto_openssl_file" ]]; then
python3 - "$crypto_openssl_file" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
src = p.read_text()
if "#include <openssl/bn.h>" not in src:
    anchor = "#include <openssl/dh.h>"
    if anchor in src:
        p.write_text(src.replace(anchor, anchor + "\n#include <openssl/bn.h>", 1))
PY
fi

# CRITICAL iOS 18 / Xcode 16 SDK fix:
# Apple added POSIX.1-2024 <endian.h> in iOS 18 / macOS 15 SDK, which defines BYTE_ORDER / BIG_ENDIAN
# (without double underscores) rather than glibc's __BYTE_ORDER / __BIG_ENDIAN.
# In rfbproto.h, `#if __BYTE_ORDER == __BIG_ENDIAN` evaluates undefined macros as `0 == 0` -> TRUE,
# falsely defining LIBVNCSERVER_WORDS_BIGENDIAN=1 on little-endian ARM64 iOS and causing 0.9.15 Tight
# decoder to byte-swap 32-bit pixels [B,G,R,0] -> [0,R,G,B] (making the whole screen yellow)!
rfbproto_file=$(find "$vncclient_source" -name "rfbproto.h" | head -n 1);
if [[ -n "$rfbproto_file" && -f "$rfbproto_file" ]]; then
python3 - "$rfbproto_file" <<'PY'
import pathlib, re, sys
p = pathlib.Path(sys.argv[1])
src = p.read_text()
fixed = re.sub(
    r'(#\s*if\s+)__BYTE_ORDER\s*==\s*__BIG_ENDIAN',
    r'\1(defined(__BYTE_ORDER) && defined(__BIG_ENDIAN) && (__BYTE_ORDER == __BIG_ENDIAN)) || (defined(BYTE_ORDER) && defined(BIG_ENDIAN) && (BYTE_ORDER == BIG_ENDIAN))',
    src
)
if fixed != src:
    p.write_text(fixed)
    print("Patched rfbproto.h endian.h check for Apple iOS 18 SDK")
assert not re.search(r'#\s*if\s+__BYTE_ORDER\s*==\s*__BIG_ENDIAN', p.read_text()), "Unguarded __BYTE_ORDER check still present!"
PY
fi

cmake -DCMAKE_BUILD_TYPE=Release .. -DCMAKE_TOOLCHAIN_FILE="$porting_root/../ios-cmake/ios.toolchain.cmake" \
  -DCMAKE_POLICY_VERSION_MINIMUM=3.5 \
  -DPLATFORM="$platform" \
  -DBUILD_SHARED_LIBS=OFF \
  -DWITH_OPENSSL=ON \
  -DWITH_ZLIB=ON \
  -DWITH_GNUTLS=OFF \
  -DWITH_GCRYPT=OFF \
  -DWITH_LZO=OFF \
  -DWITH_JPEG=ON \
  -DJPEG_INCLUDE_DIR="$jpeg_install_dir/include" \
  -DJPEG_LIBRARY="$jpeg_install_dir/lib/libjpeg.a" \
  -DWITH_PNG=OFF \
  -DWITH_SDL=OFF \
  -DWITH_GTK=OFF \
  -DWITH_LIBSSH2=OFF \
  -DWITH_SYSTEMD=OFF \
  -DWITH_FFMPEG=OFF \
  -DWITH_SASL=OFF \
  -DWITH_WEBSOCKETS=OFF \
  -DWITH_EXAMPLES=OFF \
  -DWITH_TESTS=OFF \
  -DOPENSSL_INCLUDE_DIR="$output_dir/include" \
  -DOPENSSL_SSL_LIBRARY="$target_dir/libssl.a" \
  -DOPENSSL_CRYPTO_LIBRARY="$target_dir/libcrypto.a";

cmake --build . --target vncclient --parallel;

# Locate generated rfbconfig.h and verify Tight/JPEG support is compiled in
rfbconfig_path=$(find . -name "rfbconfig.h" | head -n 1);
[[ -n "$rfbconfig_path" && -s "$rfbconfig_path" ]] || {
  echo "❌ ERROR: generated rfbconfig.h not found under build directory!";
  exit 1;
}
grep -q "^#define LIBVNCSERVER_HAVE_LIBJPEG" "$rfbconfig_path" || {
  echo "❌ ERROR: LIBVNCSERVER_HAVE_LIBJPEG not defined in $rfbconfig_path!";
  exit 1;
}
if grep -q "^#define LIBVNCSERVER_WORDS_BIGENDIAN" "$rfbconfig_path"; then
  echo "❌ ERROR: LIBVNCSERVER_WORDS_BIGENDIAN must NOT be defined on little-endian iOS!";
  exit 1;
fi

# Stage public rfb headers (supports both 0.9.15 include/rfb/ and 0.9.14 rfb/)
rm -rf "$output_dir/include/rfb";
mkdir -pv "$output_dir/include/rfb";
if [[ -d "$vncclient_source/include/rfb" ]]; then
  cp -av "$vncclient_source/include/rfb/"* "$output_dir/include/rfb/";
elif [[ -d "$vncclient_source/rfb" ]]; then
  cp -av "$vncclient_source/rfb/"* "$output_dir/include/rfb/";
else
  echo "❌ ERROR: Could not locate rfb header directory in $vncclient_source";
  exit 1;
fi
cp -av "$rfbconfig_path" "$output_dir/include/rfb/rfbconfig.h";

# Verify 0.9.15 Extended UTF-8 Clipboard APIs are present in staged headers
grep -q "GotXCutTextUTF8" "$output_dir/include/rfb/rfbclient.h" || {
  echo "❌ ERROR: GotXCutTextUTF8 not found in rfbclient.h (expected LibVNCServer >= 0.9.15)!";
  exit 1;
}
grep -q "SendClientCutTextUTF8" "$output_dir/include/rfb/rfbclient.h" || {
  echo "❌ ERROR: SendClientCutTextUTF8 not found in rfbclient.h (expected LibVNCServer >= 0.9.15)!";
  exit 1;
}

built_libvncclient=$(find . -name "libvncclient.a" | head -n 1);
[[ -n "$built_libvncclient" && -s "$built_libvncclient" ]] || {
  echo "❌ ERROR: libvncclient.a was not produced under build directory!";
  exit 1;
}

# Merge libjpeg.a into libvncclient.a so VNCClient.framework links Tight+JPEG via -lvncclient seamlessly
xcrun libtool -static -o libvncclient_merged.a "$built_libvncclient" "$jpeg_install_dir/lib/libjpeg.a";
cp -av libvncclient_merged.a "$target_dir/libvncclient.a";

echo "✅ Done (LibVNCServer 0.9.15 Release + Tight/JPEG + UTF-8 Extended Clipboard enabled).";
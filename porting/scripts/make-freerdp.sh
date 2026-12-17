#!/bin/bash

set -e
set -x

porting_root=$(pwd)
output_dir=$(cd "$output_dir" && pwd)
freerdp_source=$(cd "../external/" && pwd)/FreeRDP

[[ -d "$freerdp_source" ]] || {
  echo "❌ ERROR: Cannot find FreeRDP source at $freerdp_source"
  echo "- Please clone https://github.com/FreeRDP/FreeRDP.git (tag 3.20.2) into external/FreeRDP."
  exit 1
}

# Extract target and platform (e.g. iphoneos/arm64:OS64)
# shellcheck disable=SC2154
target_name=$(echo "$target" | cut -d: -f1)
platform=$(echo "$target" | cut -d: -f2)

echo "Compiling target $target_name for FreeRDP 3.x static iOS library (Release + OpenSSL + FFmpeg/H.264 + CLIPRDR/DISP/RDPSND)..."
target_dir="$output_dir/$target_name"
[[ ! -d "$target_dir" ]] && mkdir -pv "$target_dir"
target_dir=$(cd "$target_dir" && pwd)

# Verify prerequisite iOS static libraries (OpenSSL & FFmpeg) exist
for req_lib in libssl.a libcrypto.a libavcodec.a libavutil.a libswscale.a libswresample.a; do
  [[ -s "$target_dir/$req_lib" ]] || {
    echo "❌ ERROR: Missing prerequisite static library: $target_dir/$req_lib"
    echo "- Run 'make openssl' and 'make ffmpeg' before 'make freerdp'."
    exit 1
  }
done

sdk_name="iphoneos"
if [[ "$target_name" == iphonesimulator/* ]]; then
  sdk_name="iphonesimulator"
fi
sdk_path=$(xcrun --sdk "$sdk_name" --show-sdk-path)

build_dir="$freerdp_source/build-$platform"
rm -rf "$build_dir"
mkdir -pv "$build_dir/pkgconfig"

# Rewrite staged FFmpeg .pc files to guarantee exact prefix/libdir/includedir paths
if [[ -d "$output_dir/lib/pkgconfig" ]]; then
  for pc in "$output_dir"/lib/pkgconfig/*.pc; do
    [[ -f "$pc" ]] || continue
    base=$(basename "$pc")
    sed -e "s|^prefix=.*|prefix=$output_dir|" \
        -e "s|^libdir=.*|libdir=$target_dir|" \
        -e "s|^includedir=.*|includedir=$output_dir/include|" \
        "$pc" > "$build_dir/pkgconfig/$base"
  done
fi

# Isolate pkg-config to rewritten iOS libs so host Homebrew FFmpeg/OpenSSL are never picked up
export PKG_CONFIG_PATH="$build_dir/pkgconfig"
export PKG_CONFIG_LIBDIR="$build_dir/pkgconfig"

pkg_config_bin=$(command -v pkg-config || true)
[[ -n "$pkg_config_bin" && -x "$pkg_config_bin" ]] || {
  echo "❌ ERROR: pkg-config not found in PATH!"
  exit 1
}
echo "==> Using pkg-config: $pkg_config_bin"
"$pkg_config_bin" --modversion libavcodec libavutil libswscale libswresample || true

cmake -S "$freerdp_source" -B "$build_dir" \
  -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_TOOLCHAIN_FILE="$porting_root/../ios-cmake/ios.toolchain.cmake" \
  -DCMAKE_POLICY_VERSION_MINIMUM=3.5 \
  -DPKG_CONFIG_EXECUTABLE="$pkg_config_bin" \
  -DCMAKE_FIND_ROOT_PATH="$sdk_path;$output_dir" \
  -DCMAKE_FIND_ROOT_PATH_MODE_INCLUDE=BOTH \
  -DCMAKE_FIND_ROOT_PATH_MODE_LIBRARY=BOTH \
  -DCMAKE_PREFIX_PATH="$output_dir" \
  -DCMAKE_INCLUDE_PATH="$output_dir/include" \
  -DCMAKE_LIBRARY_PATH="$target_dir" \
  -DPLATFORM="$platform" \
  -DDEPLOYMENT_TARGET=15.0 \
  -DENABLE_BITCODE=OFF \
  -DENABLE_ARC=OFF \
  -DBUILD_SHARED_LIBS=OFF \
  -DSTATIC_CHANNELS=ON \
  -DWITH_CLIENT=ON \
  -DWITH_CLIENT_COMMON=ON \
  -DWITH_CLIENT_CHANNELS=ON \
  -DWITH_CHANNELS=ON \
  -DWITH_CLIENT_SDL=OFF \
  -DWITH_CLIENT_MAC=OFF \
  -DWITH_SERVER=OFF \
  -DWITH_SHADOW=OFF \
  -DWITH_PROXY=OFF \
  -DWITH_SAMPLE=OFF \
  -DWITH_MANPAGES=OFF \
  -DWITH_TESTS=OFF \
  -DWITH_OPENSSL=ON \
  -DOPENSSL_ROOT_DIR="$output_dir" \
  -DOPENSSL_INCLUDE_DIR="$output_dir/include" \
  -DOPENSSL_SSL_LIBRARY="$target_dir/libssl.a" \
  -DOPENSSL_CRYPTO_LIBRARY="$target_dir/libcrypto.a" \
  -DWITH_ZLIB=ON \
  -DZLIB_INCLUDE_DIR="$sdk_path/usr/include" \
  -DZLIB_LIBRARY="$sdk_path/usr/lib/libz.tbd" \
  -DWITH_FFMPEG=ON \
  -DWITH_SWSCALE=ON \
  -DWITH_VIDEO_FFMPEG=ON \
  -DWITH_DSP_FFMPEG=ON \
  -DAVCODEC_INCLUDE_DIR="$output_dir/include" \
  -DAVCODEC_INCLUDE_DIRS="$output_dir/include" \
  -DAVCODEC_LIBRARY="$target_dir/libavcodec.a" \
  -DAVCODEC_LIBRARIES="$target_dir/libavcodec.a" \
  -DAVUTIL_INCLUDE_DIR="$output_dir/include" \
  -DAVUTIL_INCLUDE_DIRS="$output_dir/include" \
  -DAVUTIL_LIBRARY="$target_dir/libavutil.a" \
  -DAVUTIL_LIBRARIES="$target_dir/libavutil.a" \
  -DSWSCALE_INCLUDE_DIR="$output_dir/include" \
  -DSWSCALE_INCLUDE_DIRS="$output_dir/include" \
  -DSWSCALE_LIBRARY="$target_dir/libswscale.a" \
  -DSWSCALE_LIBRARIES="$target_dir/libswscale.a" \
  -DSWRESAMPLE_INCLUDE_DIR="$output_dir/include" \
  -DSWRESAMPLE_INCLUDE_DIRS="$output_dir/include" \
  -DSWRESAMPLE_LIBRARY="$target_dir/libswresample.a" \
  -DSWRESAMPLE_LIBRARIES="$target_dir/libswresample.a" \
  -DWITH_UNICODE_BUILTIN=ON \
  -DWITH_NEON=ON \
  -DWITH_SIMD=ON \
  -DWITH_JSON_DISABLED=ON \
  -DWITH_AAD=OFF \
  -DWITH_URIPARSER=OFF \
  -DWITH_ICU=OFF \
  -DWITH_X11=OFF \
  -DWITH_WAYLAND=OFF \
  -DWITH_CUPS=OFF \
  -DWITH_PCSC=OFF \
  -DWITH_PKCS11=OFF \
  -DWITH_SMARTCARD_EMULATE=OFF \
  -DWITH_KERBEROS=OFF \
  -DWITH_KRB5=OFF \
  -DWITH_GSSAPI=OFF \
  -DWITH_CAIRO=OFF \
  -DWITH_PULSE=OFF \
  -DWITH_ALSA=OFF \
  -DWITH_OSS=OFF \
  -DWITH_LIBSYSTEMD=OFF \
  -DWITH_FUSE=OFF \
  -DWITH_FAAC=OFF \
  -DWITH_FAAD2=OFF \
  -DWITH_SOXR=OFF \
  -DWITH_LAME=OFF \
  -DWITH_OPUS=OFF \
  -DWITH_GSM=OFF \
  -DWITH_WEBVIEW=OFF \
  -DWITH_VERBOSE_WINPR_ASSERT=OFF \
  -DWITH_BINARY_VERSIONING=OFF \
  -DCHANNEL_DRDYNVC=ON \
  -DCHANNEL_DRDYNVC_CLIENT=ON \
  -DCHANNEL_RDPGFX=ON \
  -DCHANNEL_RDPGFX_CLIENT=ON \
  -DCHANNEL_CLIPRDR=ON \
  -DCHANNEL_CLIPRDR_CLIENT=ON \
  -DCHANNEL_DISP=ON \
  -DCHANNEL_DISP_CLIENT=ON \
  -DCHANNEL_RDPSND=ON \
  -DCHANNEL_RDPSND_CLIENT=ON \
  -DCHANNEL_URBDRC=OFF \
  -DCHANNEL_RDPDR=OFF \
  -DCHANNEL_AUDIN=OFF \
  -DCHANNEL_RAIL=OFF \
  -DCHANNEL_ENCOMSP=OFF \
  -DCHANNEL_REMOTEDESK=OFF \
  -DCHANNEL_DRIVE=OFF \
  -DCHANNEL_PRINTER=OFF \
  -DCHANNEL_SERIAL=OFF \
  -DCHANNEL_PARALLEL=OFF \
  -DCHANNEL_SMARTCARD=OFF \
  -DCHANNEL_VIDEO=OFF \
  -DCHANNEL_GEOMETRY=OFF \
  -DCHANNEL_LOCATION=OFF \
  -DCHANNEL_TELEMETRY=OFF \
  -DCHANNEL_AINPUT=OFF

# Build freerdp-client (transitively builds winpr, freerdp, and all static client channels)
cmake --build "$build_dir" --target freerdp-client --parallel

# Collect all built static archives (winpr, freerdp, freerdp-client, static channels)
static_libs=()
while IFS= read -r lib_path; do
  [[ -n "$lib_path" && -s "$lib_path" ]] && static_libs+=("$lib_path")
done < <(find "$build_dir" -name "*.a" -type f | sort)

if [[ ${#static_libs[@]} -eq 0 ]]; then
  echo "❌ ERROR: No static libraries (*.a) were produced under $build_dir!"
  exit 1
fi

echo "==> Merging ${#static_libs[@]} FreeRDP static archives into libfreerdp-ios.a:"
printf '  - %s\n' "${static_libs[@]}"

merged_lib="$build_dir/libfreerdp-ios.a"
xcrun libtool -static -o "$merged_lib" "${static_libs[@]}"
cp -av "$merged_lib" "$target_dir/libfreerdp-ios.a"

# Stage public headers (source + CMake-generated config/version headers)
rm -rf "$output_dir/include/freerdp3" "$output_dir/include/winpr3"
mkdir -pv "$output_dir/include/freerdp3/freerdp" "$output_dir/include/winpr3/winpr"

cp -a "$freerdp_source/include/freerdp/." "$output_dir/include/freerdp3/freerdp/"
if [[ -d "$build_dir/include/freerdp" ]]; then
  cp -a "$build_dir/include/freerdp/." "$output_dir/include/freerdp3/freerdp/"
fi
if [[ -d "$freerdp_source/winpr/include/winpr" ]]; then
  cp -a "$freerdp_source/winpr/include/winpr/." "$output_dir/include/winpr3/winpr/"
fi
if [[ -d "$build_dir/winpr/include/winpr" ]]; then
  cp -a "$build_dir/winpr/include/winpr/." "$output_dir/include/winpr3/winpr/"
fi
if [[ -d "$build_dir/include/winpr" ]]; then
  cp -a "$build_dir/include/winpr/." "$output_dir/include/winpr3/winpr/"
fi

# Verify essential headers & merged archive exist
for req_hdr in \
  "$output_dir/include/freerdp3/freerdp/freerdp.h" \
  "$output_dir/include/freerdp3/freerdp/gdi/gdi.h" \
  "$output_dir/include/freerdp3/freerdp/client/cliprdr.h" \
  "$output_dir/include/freerdp3/freerdp/client/disp.h" \
  "$output_dir/include/freerdp3/freerdp/client/rdpgfx.h" \
  "$output_dir/include/winpr3/winpr/wtypes.h"; do
  [[ -s "$req_hdr" ]] || {
    echo "❌ ERROR: Expected staged FreeRDP header missing: $req_hdr"
    exit 1
  }
done

ls -lh "$target_dir/libfreerdp-ios.a"
echo "✅ Done (FreeRDP 3.x static iOS library + OpenSSL + FFmpeg/H.264 + CLIPRDR/DISP/RDPSND ready)."

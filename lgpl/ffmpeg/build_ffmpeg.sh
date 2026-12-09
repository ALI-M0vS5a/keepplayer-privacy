#!/bin/bash
#
# Rebuilds src/main/jniLibs/<abi>/libffmpegJNI.so: FFmpeg (LGPL configuration, audio decoders
# only) linked statically into media3's Apache-2.0 JNI wrapper (src/main/jni/ffmpeg_jni.cc).
#
# Usage: scripts/build_ffmpeg.sh [ndk-path]
#   ndk-path defaults to $ANDROID_NDK_HOME, then $ANDROID_HOME/ndk/27.0.12077973.
# Env: FFMPEG_TAG (default n6.0.1), WORK_DIR (default <module>/build/ffmpeg-native),
#      ABIS (default "arm64-v8a armeabi-v7a x86_64 x86").
#
# Needs only git, make, perl and the NDK. No nasm: x86 assembly is disabled.
#
# LGPL: this script must never pass --enable-gpl, --enable-nonfree or --enable-version3, and it
# fails if FFmpeg's configure ends up with any of them set.

set -euo pipefail

MODULE_DIR="$(cd "$(dirname "$0")/.." && pwd)"
SDK_DIR="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-$HOME/Library/Android/sdk}}"
NDK_PATH="${1:-${ANDROID_NDK_HOME:-$SDK_DIR/ndk/27.0.12077973}}"
FFMPEG_TAG="${FFMPEG_TAG:-n6.0.1}"
FFMPEG_REPO="${FFMPEG_REPO:-https://github.com/FFmpeg/FFmpeg.git}"
WORK_DIR="${WORK_DIR:-$MODULE_DIR/build/ffmpeg-native}"
ABIS="${ABIS:-arm64-v8a armeabi-v7a x86_64 x86}"
API=24
JOBS="$(sysctl -n hw.ncpu 2>/dev/null || nproc 2>/dev/null || echo 4)"

ENABLED_DECODERS=(
  vorbis opus flac alac pcm_mulaw pcm_alaw mp3 amrnb amrwb aac ac3 eac3 dca mlp truehd
)

case "$(uname -s)" in
  Darwin) HOST_TAG=darwin-x86_64 ;;
  Linux) HOST_TAG=linux-x86_64 ;;
  *) echo "Unsupported host $(uname -s)" >&2; exit 1 ;;
esac
TOOLCHAIN="$NDK_PATH/toolchains/llvm/prebuilt/$HOST_TAG"
BIN="$TOOLCHAIN/bin"
[[ -x "$BIN/clang" ]] || { echo "No NDK toolchain at $TOOLCHAIN" >&2; exit 1; }

SRC="$WORK_DIR/ffmpeg"
if [[ ! -d "$SRC" ]]; then
  mkdir -p "$WORK_DIR"
  git clone --depth 1 --branch "$FFMPEG_TAG" "$FFMPEG_REPO" "$SRC"
fi

PAGE_FLAGS="-Wl,-z,max-page-size=16384 -Wl,-z,common-page-size=16384"

COMMON_OPTIONS=(
  --target-os=android
  --enable-cross-compile
  --enable-pic
  --enable-static
  --disable-shared
  --disable-doc
  --disable-programs
  --disable-everything
  --disable-autodetect
  --disable-avdevice
  --disable-avformat
  --disable-swscale
  --disable-postproc
  --disable-avfilter
  --disable-network
  --disable-symver
  --disable-v4l2-m2m
  --disable-vulkan
  --disable-debug
  --enable-swresample
  --nm="$BIN/llvm-nm"
  --ar="$BIN/llvm-ar"
  --ranlib="$BIN/llvm-ranlib"
  --strip="$BIN/llvm-strip"
)
for decoder in "${ENABLED_DECODERS[@]}"; do
  COMMON_OPTIONS+=("--enable-decoder=$decoder")
done

build_abi() {
  local abi="$1" triple arch cpu cflags="" ldflags="" extra=()
  case "$abi" in
    arm64-v8a) triple=aarch64-linux-android; arch=aarch64; cpu=armv8-a ;;
    armeabi-v7a)
      triple=armv7a-linux-androideabi; arch=arm; cpu=armv7-a
      cflags="-march=armv7-a -mfloat-abi=softfp -mfpu=neon"
      ;;
    x86_64) triple=x86_64-linux-android; arch=x86_64; cpu=x86-64; extra=(--disable-x86asm) ;;
    x86) triple=i686-linux-android; arch=x86; cpu=i686; extra=(--disable-asm) ;;
    *) echo "Unknown ABI $abi" >&2; exit 1 ;;
  esac

  local cc="$BIN/${triple}${API}-clang"
  local cxx="$BIN/${triple}${API}-clang++"
  local build="$WORK_DIR/build/$abi"
  local prefix="$WORK_DIR/out/$abi"
  rm -rf "$build" "$prefix"
  mkdir -p "$build" "$prefix"

  (
    cd "$build"
    "$SRC/configure" \
      --prefix="$prefix" \
      --arch="$arch" \
      --cpu="$cpu" \
      --cc="$cc" \
      --cxx="$cxx" \
      --extra-cflags="-O2 -fPIC $cflags" \
      --extra-ldflags="$PAGE_FLAGS $ldflags" \
      "${extra[@]+"${extra[@]}"}" \
      "${COMMON_OPTIONS[@]}"
    for flag in CONFIG_GPL CONFIG_NONFREE CONFIG_VERSION3; do
      grep -q "^#define $flag 0$" config.h || { echo "$flag is not 0: refusing" >&2; exit 1; }
    done
    make -j"$JOBS"
    make install-libs install-headers
  )

  local out="$MODULE_DIR/src/main/jniLibs/$abi"
  mkdir -p "$out"
  local bsymbolic=""
  [[ "$abi" == arm64-v8a ]] && bsymbolic="-Wl,-Bsymbolic"
  "$cxx" -shared -fPIC -O2 -std=c++11 \
    -fvisibility=hidden -fvisibility-inlines-hidden \
    -I"$prefix/include" \
    "$MODULE_DIR/src/main/jni/ffmpeg_jni.cc" \
    -L"$prefix/lib" -lswresample -lavcodec -lavutil \
    -landroid -llog -lm \
    -static-libstdc++ \
    -Wl,--no-undefined -Wl,--build-id=sha1 -Wl,-soname,libffmpegJNI.so \
    -Wl,--exclude-libs,ALL -Wl,--gc-sections \
    $bsymbolic $PAGE_FLAGS \
    -o "$out/libffmpegJNI.so"
  "$BIN/llvm-strip" --strip-unneeded "$out/libffmpegJNI.so"

  if "$BIN/llvm-readelf" -lW "$out/libffmpegJNI.so" | awk '$1=="LOAD" && $NF!="0x4000" {bad=1} END {exit !bad}'; then
    echo "$abi: a LOAD segment is not 16 KB aligned" >&2
    exit 1
  fi
  echo "$abi: $(du -h "$out/libffmpegJNI.so" | cut -f1)"
}

for abi in $ABIS; do
  build_abi "$abi"
done

echo "FFmpeg $FFMPEG_TAG ($(git -C "$SRC" rev-parse HEAD)) built for: $ABIS"

#!/bin/sh
# Build voxrec for Android with the NDK.  Usage: build.sh [aarch64|x86_64]
# aarch64 is the phones; x86_64 is the emulator on Zone.
set -eu
arch=${1:-aarch64}
ndk=${ANDROID_NDK:-$HOME/storage/tt-mirror-emu/sdk/ndk/29.0.14206865}
here=$(cd "$(dirname "$0")" && pwd)
out=${OUT:-/tmp/voxrec-$arch}
# API 29 is the minimum of the Emacs builds we install (emacs-*-29-*.apk).
"$ndk/toolchains/llvm/prebuilt/linux-x86_64/bin/$arch-linux-android29-clang" \
  -O2 -Wall -Wextra -o "$out" "$here/voxrec.c" -laaudio -lm
echo "$out"

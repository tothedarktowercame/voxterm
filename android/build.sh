#!/bin/sh
# Build voxrec (default) or voxplay. Usage: PROG=voxplay build.sh [aarch64|x86_64|host]
# aarch64 is the phones; x86_64 is the emulator on Zone; host is Zone itself.
set -eu
arch=${1:-aarch64}
prog=${PROG:-voxrec}
case "$prog" in
  voxrec) host_define=VOXREC_HOST ;;
  voxplay) host_define=VOXPLAY_HOST ;;
  *) echo "build.sh: unknown program: $prog" >&2; exit 2 ;;
esac
here=$(cd "$(dirname "$0")" && pwd)
if [ "$arch" = host ]; then
  out=${OUT:-/tmp/$prog-host}
  cc -O2 -Wall -Wextra -D"$host_define" -o "$out" "$here/$prog.c" -lm
  echo "$out"; exit 0
fi
ndk=${ANDROID_NDK:-$HOME/storage/tt-mirror-emu/sdk/ndk/29.0.14206865}
out=${OUT:-/tmp/$prog-$arch}
# API 29 is the minimum of the Emacs builds we install (emacs-*-29-*.apk).
"$ndk/toolchains/llvm/prebuilt/linux-x86_64/bin/$arch-linux-android29-clang" \
  -O2 -Wall -Wextra -o "$out" "$here/$prog.c" -laaudio -lm
echo "$out"

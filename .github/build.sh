#!/usr/bin/env bash
# Builds the C API as a shared library for one or more targets (android-arm64,
# android-arm, android-x64, macos-arm64, linux-x64, win-x64), staging each as
# dist/<target>-<library>. Android wants ANDROID_NDK_ROOT.
set -euo pipefail

targets=("$@")
if [ ${#targets[@]} -eq 0 ]; then
  echo "usage: build.sh <target> [<target>...]" >&2
  exit 2
fi

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)

# Edition 2024 wants 1.85 or later; pinned so a release means one compiler.
RUST_TOOLCHAIN=1.101.0
ANDROID_API=26
export MACOSX_DEPLOYMENT_TARGET=15.0

triple_for() {
  case $1 in
    android-arm64) echo aarch64-linux-android ;;
    android-arm)   echo armv7-linux-androideabi ;;
    android-x64)   echo x86_64-linux-android ;;
    macos-arm64)   echo aarch64-apple-darwin ;;
    linux-x64)     echo x86_64-unknown-linux-gnu ;;
    win-x64)       echo x86_64-pc-windows-msvc ;;
    *) echo "unknown target: $1" >&2; exit 2 ;;
  esac
}

library_for() {
  case $1 in
    macos-*) echo libtinyasr.dylib ;;
    win-*)   echo tinyasr.dll ;;
    *)       echo libtinyasr.so ;;
  esac
}

triples=()
for target in "${targets[@]}"; do triples+=("$(triple_for "$target")"); done
rustup toolchain install "$RUST_TOOLCHAIN" --profile minimal \
  --target "$(IFS=,; echo "${triples[*]}")" --no-self-update
cargo=(cargo "+$RUST_TOOLCHAIN")

mkdir -p "$root/dist"
for target in "${targets[@]}"; do
  triple=$(triple_for "$target")
  lib=$(library_for "$target")
  flags=()
  case $target in
    android-*)
      ndk=${ANDROID_NDK_ROOT:?ANDROID_NDK_ROOT must point at an NDK}
      host=$(uname -s | tr '[:upper:]' '[:lower:]')-x86_64
      clang=${triple/armv7/armv7a}
      linker=$ndk/toolchains/llvm/prebuilt/$host/bin/$clang$ANDROID_API-clang
      export "CARGO_TARGET_$(printf '%s' "$triple" | tr 'a-z-' 'A-Z_')_LINKER=$linker"
      # Android 15 devices may use 16 KB pages, and refuse a library aligned
      # for 4 KB.
      flags+=(-C "link-arg=-Wl,-z,max-page-size=16384")
      # The ARM kernels are NEON assembly, which Rust's armv7 Android target
      # leaves off; every armv7 device Android 26 runs on has it.
      if [ "$target" = android-arm ]; then flags+=(-C target-feature=+neon); fi
      ;;
    macos-*)
      flags+=(-C "link-arg=-Wl,-install_name,@rpath/libtinyasr.dylib")
      ;;
    win-*)
      # No VC++ redistributable to depend on.
      flags+=(-C target-feature=+crt-static)
      ;;
  esac
  # The crate builds a staticlib alone; FFI wants a shared library.
  # No --locked: it has no dependencies and commits no Cargo.lock.
  (cd "$root" && "${cargo[@]}" rustc --quiet --release \
    --features c-api --crate-type cdylib --target "$triple" \
    --config profile.release.strip=true -- ${flags[@]+"${flags[@]}"})
  cp "$root/target/$triple/release/$lib" "$root/dist/$target-$lib"
  echo "staged dist/$target-$lib"
done

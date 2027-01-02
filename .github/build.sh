#!/usr/bin/env bash
# Builds the C API as a shared library for one or more targets (android-arm64,
# android-arm, android-x64, macos-arm64, linux-x64, win-x64, ios), staging each
# as dist/<target>-<library>. Android wants ANDROID_NDK_ROOT. `ios` is the
# device and arm64 simulator slices as dist/ios-tinyasr.xcframework.zip: the
# App Store takes a dynamic library only inside a framework.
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
# Entoli's iOS minimum.
export IPHONEOS_DEPLOYMENT_TARGET=26.0

triple_for() {
  case $1 in
    android-arm64) echo aarch64-linux-android ;;
    android-arm)   echo armv7-linux-androideabi ;;
    android-x64)   echo x86_64-linux-android ;;
    macos-arm64)   echo aarch64-apple-darwin ;;
    ios-arm64)     echo aarch64-apple-ios ;;
    ios-sim-arm64) echo aarch64-apple-ios-sim ;;
    linux-x64)     echo x86_64-unknown-linux-gnu ;;
    win-x64)       echo x86_64-pc-windows-msvc ;;
    *) echo "unknown target: $1" >&2; exit 2 ;;
  esac
}

library_for() {
  case $1 in
    macos-*|ios-*) echo libtinyasr.dylib ;;
    win-*)   echo tinyasr.dll ;;
    *)       echo libtinyasr.so ;;
  esac
}

# `ios` is two slices packed as one framework after the loop.
slices=()
ios=
for target in "${targets[@]}"; do
  if [ "$target" = ios ]; then
    slices+=(ios-arm64 ios-sim-arm64)
    ios=1
  else
    slices+=("$target")
  fi
done

triples=()
for slice in "${slices[@]}"; do triples+=("$(triple_for "$slice")"); done
rustup toolchain install "$RUST_TOOLCHAIN" --profile minimal \
  --target "$(IFS=,; echo "${triples[*]}")" --no-self-update
cargo=(cargo "+$RUST_TOOLCHAIN")

mkdir -p "$root/dist"
for slice in "${slices[@]}"; do
  triple=$(triple_for "$slice")
  lib=$(library_for "$slice")
  flags=()
  case $slice in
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
      if [ "$slice" = android-arm ]; then flags+=(-C target-feature=+neon); fi
      ;;
    macos-*)
      flags+=(-C "link-arg=-Wl,-install_name,@rpath/libtinyasr.dylib")
      ;;
    ios-*)
      flags+=(-C "link-arg=-Wl,-install_name,@rpath/tinyasr.framework/tinyasr")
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
  case $slice in
    ios-*) ;;
    *)
      cp "$root/target/$triple/release/$lib" "$root/dist/$slice-$lib"
      echo "staged dist/$slice-$lib"
      ;;
  esac
done

if [ -n "$ios" ]; then
  api=$(sed -n 's/.*Version of the library[^:]*: \([0-9]*\)\..*/\1/p' "$root/include/tinyasr.h")
  work=$root/target/ios-frameworks
  rm -rf "$work"
  args=()
  for slice in ios-arm64 ios-sim-arm64; do
    # iOS frameworks are shallow: the binary and Info.plist at the root.
    fw=$work/$slice/tinyasr.framework
    mkdir -p "$fw"
    cp "$root/target/$(triple_for "$slice")/release/libtinyasr.dylib" "$fw/tinyasr"
    cat > "$fw/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>io.byterepair.tinyasr</string>
  <key>CFBundleName</key><string>tinyasr</string>
  <key>CFBundleExecutable</key><string>tinyasr</string>
  <key>CFBundlePackageType</key><string>FMWK</string>
  <key>CFBundleShortVersionString</key><string>$api.0</string>
  <key>CFBundleVersion</key><string>$api</string>
  <key>MinimumOSVersion</key><string>$IPHONEOS_DEPLOYMENT_TARGET</string>
</dict>
</plist>
EOF
    args+=(-framework "$fw")
  done
  xcodebuild -create-xcframework "${args[@]}" -output "$work/tinyasr.xcframework" >/dev/null
  (cd "$work" && ditto -c -k --keepParent tinyasr.xcframework "$root/dist/ios-tinyasr.xcframework.zip")
  echo "staged dist/ios-tinyasr.xcframework.zip"
fi

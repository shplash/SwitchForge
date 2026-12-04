#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
export PATH="$HOME/.cargo/bin:$PATH"
export RUSTUP_IO_THREADS=1
export CARGO_BUILD_JOBS="${CARGO_BUILD_JOBS:-2}"
platform="${1:-${PLATFORM_NAME:-macosx}}"
architectures="${ARCHS:-$(uname -m)}"
python3 Scripts/vendor-x18-producer.py
for architecture in $architectures; do
  case "$platform:$architecture" in
    iphoneos:arm64) target=aarch64-apple-ios ;;
    iphonesimulator:arm64) target=aarch64-apple-ios-sim ;;
    iphonesimulator:x86_64) target=x86_64-apple-ios ;;
    macosx:arm64) target=aarch64-apple-darwin ;;
    macosx:x86_64) target=x86_64-apple-darwin ;;
    *) printf 'Unsupported producer build platform: %s:%s\n' "$platform" "$architecture" >&2; exit 64 ;;
  esac
  command -v cargo >/dev/null
  command -v rustup >/dev/null
  rustup toolchain install 1.100.1 --profile minimal --no-self-update
  rustup target add --toolchain 1.100.1 "$target"
  export IPHONEOS_DEPLOYMENT_TARGET="${IPHONEOS_DEPLOYMENT_TARGET:-16.0}"
  export MACOSX_DEPLOYMENT_TARGET=13.0
  export SDKROOT
  SDKROOT=$(xcrun --sdk "$platform" --show-sdk-path)
  cargo +1.100.1 build --locked --release --manifest-path Producer/Cargo.toml --target "$target" --lib
  directory="Producer/lib/$platform/$architecture"
  mkdir -p "$directory"
  cp "Producer/target/$target/release/libswitchforge_x18.a" "$directory/libswitchforge_x18.a"
  xcrun lipo -info "$directory/libswitchforge_x18.a"
done

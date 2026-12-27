#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

output=Vendor/VoiceASR/libtinyasr.dylib
cargo=$(command -v cargo || true)
if [[ -z "$cargo" && -x "$HOME/.cargo/bin/cargo" ]]; then
    cargo="$HOME/.cargo/bin/cargo"
fi
if [[ -z "$cargo" ]]; then
    echo "Install Rust with Cargo to build the TinyASR voice engine." >&2
    exit 1
fi

case "$(uname -m)" in
    arm64) target=aarch64-apple-darwin ;;
    x86_64) target=x86_64-apple-darwin ;;
    *) echo "Unsupported Mac architecture for TinyASR." >&2; exit 1 ;;
esac

build="$PWD/Vendor/VoiceASR/build-$target"
mkdir -p "$build/source" "$(dirname "$output")"
rsync -a TinyASRCore/ "$build/source/"
export CARGO_TARGET_DIR="$build/target"
export MACOSX_DEPLOYMENT_TARGET=${MACOSX_DEPLOYMENT_TARGET:-15.0}
"$cargo" rustc --manifest-path "$build/source/Cargo.toml" --target "$target" \
    --release --offline --features c-api --lib --crate-type cdylib \
    -- -C link-arg=-Wl,-install_name,@rpath/libtinyasr.dylib --remap-path-prefix "$build/source=TinyASRCore"
library="$CARGO_TARGET_DIR/$target/release/libtinyasr.dylib"
if ! cmp -s "$library" "$output"; then
    staged=$(mktemp "$output.XXXXXXXX")
    trap 'unlink "$staged" 2>/dev/null || true' EXIT
    cp -p "$library" "$staged"
    mv -f "$staged" "$output"
fi

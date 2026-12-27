#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

piper_version=2023.11.14-2
phonemize_version=2023.11.14-4
case "$(uname -m)" in
    arm64)
        architecture=aarch64
        piper_digest=6b1eb03b3735946cb35216e063e7eebcc33a6bbf5dd96ec0217959bf1cdcb0cc
        phonemize_digest=78a9c28b3c94baf6e9526b2e386ce547909abaec4f31aadd7e16b01fbfe5f322
        ;;
    x86_64)
        architecture=x64
        piper_digest=ced85c0a3df13945b1e623b878a48fdc2854d5c485b4b67f62857cf551deaf8b
        phonemize_digest=9ec6e300c0d012a663758bc45a097b47ee759761a3b91c7742de042af789d84b
        ;;
    *) echo "Piper requires macOS on Apple Silicon or Intel." >&2; exit 1 ;;
esac
out=Vendor/VoicePiper
stamp=".stamp-$piper_version-$phonemize_version-$architecture-1"
if [[ -f "$out/$stamp" ]]; then exit 0; fi

mkdir -p .build Vendor
stage=$(mktemp -d Vendor/.voice-piper.XXXXXXXX)
trap 'rm -rf "$stage"' EXIT
trap 'exit 1' HUP INT TERM
download() {
    curl --fail --location --retry 3 --silent --show-error --proto '=https' --proto-redir '=https' "$1" -o "$2"
}
archive() {
    if [[ ! -s "$2" ]] || ! echo "$3  $2" | shasum -c -a 256 -s; then
        local partial="$stage/$(basename "$2")"
        download "$1" "$partial"
        echo "$3  $partial" | shasum -c -a 256
        mv -f "$partial" "$2"
    fi
    tar -xzf "$2" -C "$stage"
}
archive "https://github.com/rhasspy/piper/releases/download/$piper_version/piper_macos_$architecture.tar.gz" \
    ".build/piper-$piper_version-$architecture.tgz" "$piper_digest"
archive "https://github.com/rhasspy/piper-phonemize/releases/download/$phonemize_version/piper-phonemize_macos_$architecture.tar.gz" \
    ".build/piper-phonemize-$phonemize_version-$architecture.tgz" "$phonemize_digest"

# The macOS Piper archive lacks the dylibs referenced by its executable.
# The separate phonemize release supplies all three at the expected ABI versions.
prepared="$stage/VoicePiper"
mkdir -p "$prepared/Licenses"
cp "$stage/piper/piper" "$stage/piper/libtashkeel_model.ort" "$prepared/"
ditto "$stage/piper/espeak-ng-data" "$prepared/espeak-ng-data"
for library in libespeak-ng.1.dylib libpiper_phonemize.1.dylib libonnxruntime.1.14.1.dylib; do
    cp -L "$stage/piper-phonemize/lib/$library" "$prepared/$library"
done
install_name_tool -add_rpath @executable_path "$prepared/piper"
download "https://raw.githubusercontent.com/rhasspy/piper/$piper_version/LICENSE.md" "$prepared/Licenses/Piper.txt"
download "https://raw.githubusercontent.com/rhasspy/piper-phonemize/$phonemize_version/LICENSE.md" "$prepared/Licenses/PiperPhonemize.txt"
espeak_version=0f65aa301e0d6bae5e172cc74197d32a6182200f
download "https://raw.githubusercontent.com/rhasspy/espeak-ng/$espeak_version/COPYING" "$prepared/Licenses/ESpeakNG.txt"
download "https://raw.githubusercontent.com/microsoft/onnxruntime/v1.14.1/LICENSE" "$prepared/Licenses/ONNXRuntime.txt"
download "https://raw.githubusercontent.com/microsoft/onnxruntime/v1.14.1/ThirdPartyNotices.txt" "$prepared/Licenses/ONNXRuntimeThirdParty.txt"
download "https://raw.githubusercontent.com/mush42/libtashkeel/main/LICENSE" "$prepared/Licenses/LibTashkeel.txt"
cat > "$prepared/Licenses/Sources.txt" <<SOURCES
Piper: https://github.com/rhasspy/piper/tree/$piper_version
Piper Phonemize: https://github.com/rhasspy/piper-phonemize/tree/$phonemize_version
eSpeak NG: https://github.com/rhasspy/espeak-ng/tree/$espeak_version
ONNX Runtime: https://github.com/microsoft/onnxruntime/tree/v1.14.1
LibTashkeel: https://github.com/mush42/libtashkeel
SOURCES

SIGN_IDENTITY=- ./Scripts/voices-sign.sh "$prepared"
"$prepared/piper" --version >/dev/null
touch "$prepared/$stamp"
if [[ -d "$out" ]]; then mv "$out" "$stage/previous"; fi
if ! mv -h "$prepared" "$out"; then
    if [[ -d "$stage/previous" ]]; then mv -h "$stage/previous" "$out"; fi
    exit 1
fi

#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p Vendor .build

# Pin the iPhone library code and card assets, independently of any local checkout.
source_version=4d3a8d4bfb37b3d9493dd27f809937188addee4f
llama_version=b13171
kiwix_version=14.2.1-2
stage="$(mktemp -d .build/bootstrap.XXXXXXXX)"
trap 'rm -rf "$stage"' EXIT

download() {
    local url="$1" digest="$2" file="$3" partial="$stage/download"
    if [[ -s "$file" ]] && echo "$digest  $file" | shasum -c -a 256 -s; then return; fi
    curl --fail --location --retry 3 --silent --show-error --proto '=https' --proto-redir '=https' "$url" -o "$partial"
    echo "$digest  $partial" | shasum -c -a 256
    mv -f "$partial" "$file"
}

# Recheck even the cached archive, then patch a fresh copy. A previous run
# may have lost generated files or stopped mid-extraction.
download "https://codeload.github.com/alexup71rus/Noikos/tar.gz/$source_version" \
    a61e35d427bde62971402fc4ab01b811af491a82215192e10dc0d4fb1702c411 .build/noikos-source.tgz
mkdir "$stage/Noikos" "$stage/Shared"
tar -xzf .build/noikos-source.tgz -C "$stage/Noikos" --strip-components=2 \
    "Noikos-$source_version/Noikos"
for file in Core/{AdapterImport,ChatReplay} Engines/{CloudDiscovery,OpenAIResponses,RemoteEngine,LocalGemma4} \
            Tools/DocumentSources \
            Skills/{SkillRuntime,SkillTools,SkillDraft,SkillSchema,NativeSkillTools,WeatherSkillTool,CurrencySkillTool}; do
    cp -p "$stage/Noikos/$file.swift" "$stage/Shared/"
done
# Desktop uses its own document reader without the iOS PDF cache.
/usr/bin/patch -s -f -F 0 "$stage/Shared/DocumentSources.swift" < Scripts/DocumentSources.patch
/usr/bin/patch -s -f -F 0 "$stage/Shared/ChatReplay.swift" < Scripts/ChatReplay.patch
# Keep the cards in sync with iOS while the common engine stays on its pinned revision.
/usr/bin/patch -s -f -F 0 -p1 -d "$stage/Noikos/Skills/Bundled" < Scripts/SkillCards.patch
# Keep the reminder menu and native bindings consistent with the bundled skill.
/usr/bin/patch -s -f -F 0 -p1 -d "$stage" < Scripts/Reminders.patch
mkdir -p Vendor/Noikos Sources/Shared Bridge/Generated Bridge/include
# ditto merges directories, so previously shipped games would otherwise survive rebuilds.
rm -rf "$stage/Noikos/Skills/Bundled/"{astronomy,beacons,game,loom,quiz,trip}
rm -rf Vendor/Noikos/Skills/Bundled
ditto "$stage/Noikos" Vendor/Noikos
cp -p "$stage/Shared/"*.swift Sources/Shared/
rm -f Sources/Shared/QuizDeck.swift
cp -p "$stage/Noikos/Kiwix/ZIMBridge.h" Bridge/include/
cp -p "$stage/Noikos/Kiwix/ZIMBridge.mm" Bridge/Generated/

if [[ ! -d Vendor/llama.xcframework/macos-arm64_x86_64/llama.framework ]]; then
    download "https://github.com/ggml-org/llama.cpp/releases/download/$llama_version/llama-$llama_version-xcframework.zip" \
        63ce4af225bd12da9bfde5afe81bcb4e98c9e18a7d8ca6781e8dbc978870a271 .build/llama.zip
    unzip -qo .build/llama.zip 'build-apple/llama.xcframework/*' -d .build
    mv .build/build-apple/llama.xcframework Vendor/
fi
if [[ ! -f Vendor/CoreKiwix.xcframework/macos-arm64_x86_64/merged.a ]]; then
    download "https://download.kiwix.org/release/libkiwix/libkiwix_xcframework-$kiwix_version.tar.gz" \
        14820648788dddc3df8a89ff0820af60d7efc1cfda6c83602989455263ee1561 .build/kiwix.tar.gz
    tar -xzf .build/kiwix.tar.gz --strip-components=2 -C "$stage"
    mv "$stage/CoreKiwix.xcframework" Vendor/
fi

./Scripts/tinyasr-build.sh

# Build the small native GigaAM adapter. The speech model is fetched only by the app on request.
sherpa_version=1.13.3
case "$(uname -m)" in
    arm64) sherpa_arch=arm64; sherpa_hash=49105e206cf229f1c4cb4707275bc904874c899a1304c506707ba56b40580123 ;;
    x86_64) sherpa_arch=x64; sherpa_hash=887803fc313c49601916172e981d824074b157f426c9af2106deabb9bd7d1af4 ;;
    *) echo "Unsupported Mac architecture for GigaAM." >&2; exit 1 ;;
esac
sherpa="sherpa-onnx-v$sherpa_version-osx-$sherpa_arch-static-no-tts-lib"
raw=https://raw.githubusercontent.com
sherpa_source="$raw/k2-fsa/sherpa-onnx/v$sherpa_version"
onnx_source="$raw/microsoft/onnxruntime/v1.24.4"
gigaam_licenses=Vendor/VoiceASR/GigaAMLicenses
mkdir -p "$stage/sherpa-onnx/c-api" "$gigaam_licenses"
download "https://github.com/k2-fsa/sherpa-onnx/releases/download/v$sherpa_version/$sherpa.tar.bz2" \
    "$sherpa_hash" ".build/$sherpa.tar.bz2"
download "$sherpa_source/sherpa-onnx/c-api/c-api.h" \
    587e1039cc4ee242169494f3c0ba5baecc22482341168d88d57db965e1e77fa9 .build/sherpa-onnx-c-api-$sherpa_version.h
cp ".build/sherpa-onnx-c-api-$sherpa_version.h" "$stage/sherpa-onnx/c-api/c-api.h"
tar -xjf ".build/$sherpa.tar.bz2" -C "$stage"
xcrun clang++ -std=c++17 -O2 -mmacosx-version-min=15.0 -fvisibility=hidden -dynamiclib \
    -Wl,-dead_strip,-install_name,@rpath/libnoikos-gigaam.dylib -Wl,-exported_symbol,'_noikos_gigaam_*' \
    -I "$stage" Scripts/GigaAM/bridge.cpp "$stage/$sherpa/lib/"*.a \
    -framework Foundation -framework CoreML -framework Accelerate -o "$stage/libnoikos-gigaam.dylib"
mv "$stage/libnoikos-gigaam.dylib" Vendor/VoiceASR/
download "$sherpa_source/LICENSE" cfc7749b96f63bd31c3c42b5c471bf756814053e847c10f3eb003417bc523d30 "$gigaam_licenses/Sherpa-ONNX.txt"
download "$onnx_source/LICENSE" 2f07c72751aed99790b8a4869cf2311df85a860b22ded05fa22803587a48922c "$gigaam_licenses/ONNX-Runtime.txt"
download "$onnx_source/ThirdPartyNotices.txt" 0e07b95f3a8d6230037707c5c4a2b554d12c4cb67369669ac255635528ffcee2 "$gigaam_licenses/ONNX-Runtime-ThirdPartyNotices.txt"
download "$raw/salute-developers/GigaAM/fc30525741be9c11e4d014814a2df3113730da19/LICENSE" \
    d02ed0afc408cb4ed5eb34b233096ad8c3db8b6751cd9385276a6725dbf92925 "$gigaam_licenses/GigaAM.txt"
download "$raw/csukuangfj/kaldi-native-fbank/v1.22.3/LICENSE" cfc7749b96f63bd31c3c42b5c471bf756814053e847c10f3eb003417bc523d30 "$gigaam_licenses/KaldiNativeFbank.txt"
download "$raw/k2-fsa/kaldi-decoder/v0.3.0/LICENSE" cfc7749b96f63bd31c3c42b5c471bf756814053e847c10f3eb003417bc523d30 "$gigaam_licenses/KaldiDecoder.txt"
download "$raw/k2-fsa/kaldifst/v1.8.0/LICENSE" a682d6efd1ee5dee08a8e405c233c2c198ea70ae0718129daa83ab58cfe31c5d "$gigaam_licenses/KaldiFst.txt"
download "$raw/pkufool/simple-sentencepiece/v0.7/LICENSE" c71d239df91726fc519c6eb72d318ec65820627232b2f796219e87dcf35d0ab4 "$gigaam_licenses/SimpleSentencePiece.txt"
download "$raw/csukuangfj/openfst/v1.8.5-2026-04-11/COPYING" 4300529197035fd3452350718a0b8cee984e9412c9932d7f35fcde849fc97a4b "$gigaam_licenses/OpenFst.txt"
kiss_source="$raw/mborgerding/kissfft/febd4caeed32e33ad8b2e0bb5ea77542c40f18ec"
download "$kiss_source/COPYING" a2840585f8411be8e6826a31ef15ae65c950bd74a2437a73b013398a934ad0c6 "$gigaam_licenses/KissFFT-COPYING.txt"
download "$kiss_source/LICENSES/BSD-3-Clause" 4d6bcab46f27d6d0c878e8305d4bdcfe040d52bf6656b9771f04c9fb9902c0ed "$gigaam_licenses/KissFFT-BSD-3-Clause.txt"

./Scripts/voices-bootstrap.sh

# Noikos Search is a sibling checkout during development. Existing standalone
# builds keep the other search providers when the optional dependency is absent.
search_root="${NOIKOS_SEARCH_ROOT:-$PWD/../NoikosSearch}"
if [[ -f "$search_root/apple/build.sh" ]]; then
    "$search_root/apple/build.sh" macos "$PWD/Vendor/NoikosSearch"
elif [[ -n ${NOIKOS_SEARCH_ROOT:-} ]]; then
    echo "Missing Noikos Search project at $search_root" >&2
    exit 1
fi

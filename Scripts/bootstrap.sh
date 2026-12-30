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
            Skills/{SkillRuntime,SkillTools,SkillDraft,SkillSchema,NativeSkillTools,QuizDeck,WeatherSkillTool,CurrencySkillTool}; do
    cp -p "$stage/Noikos/$file.swift" "$stage/Shared/"
done
# Desktop uses its own document reader without the iOS PDF cache.
/usr/bin/patch -s -f -F 0 "$stage/Shared/DocumentSources.swift" < Scripts/DocumentSources.patch
/usr/bin/patch -s -f -F 0 "$stage/Shared/ChatReplay.swift" < Scripts/ChatReplay.patch
mkdir -p Vendor/Noikos Sources/Shared Bridge/Generated Bridge/include
ditto "$stage/Noikos" Vendor/Noikos
cp -p "$stage/Shared/"*.swift Sources/Shared/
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

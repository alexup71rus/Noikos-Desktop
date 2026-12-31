#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
configuration=${1:-release}
if (( $# > 1 )); then
    echo "Use debug or release" >&2
    exit 2
fi
case "$configuration" in
    release)
        name="Noikos Desktop"
        id=com.khodyrev.supergemdesktop
        output=dist
        ;;
    debug)
        name="Noikos Desktop Debug"
        id=com.khodyrev.supergemdesktop.debug
        output=.build
        ;;
    *) echo "Use debug or release" >&2; exit 2 ;;
esac
app="$output/$name.app"

check_destination() {
    if [[ -L "$output" ]] || { [[ -e "$output" ]] && [[ ! -d "$output" ]]; }; then
        echo "Expected a project directory at $PWD/$output." >&2
        exit 1
    fi
    if [[ ! -e "$app" && ! -L "$app" ]]; then
        return
    fi
    local plist="$app/Contents/Info.plist"
    if [[ -L "$app" || ! -d "$app" || -L "$app/Contents" || -L "$plist" || ! -f "$plist" ]] ||
        [[ $(plutil -extract CFBundleIdentifier raw "$plist" 2>/dev/null) != "$id" ]]; then
        echo "Another item already uses $PWD/$app." >&2
        exit 1
    fi
}

check_destination
# Keep a developer's release identity across local builds, including the Piper
# subprocess. Treat the local file as data, never as a shell script.
identity_file=.local/signing-identity
if [[ $configuration == release && -z ${SIGN_IDENTITY:-} && ( -e $identity_file || -L $identity_file ) ]]; then
    if [[ ! -f $identity_file || -L $identity_file || ! -r $identity_file ]]; then
        echo "Expected a readable local certificate fingerprint in $identity_file." >&2
        exit 1
    fi
    SIGN_IDENTITY=$(<"$identity_file")
    if [[ ! $SIGN_IDENTITY =~ ^[[:xdigit:]]{40}$ ]]; then
        echo "Expected a 40-character certificate fingerprint in $identity_file." >&2
        exit 1
    fi
    if ! security find-identity -v -p codesigning | awk -v id="$SIGN_IDENTITY" '
        $2 == toupper(id) { found = 1 }
        END { exit !found }
    '; then
        echo "No valid signing identity matches $identity_file. Check Keychain or renew the certificate." >&2
        exit 1
    fi
    export SIGN_IDENTITY
fi
export SDKROOT="$(xcrun --sdk macosx --show-sdk-path)"
./Scripts/bootstrap.sh
# Swift Build can link the executable with the deployment target as its SDK,
# putting AppKit in compatibility mode. Pass the real SDK to the linker.
minimum=$(plutil -extract LSMinimumSystemVersion raw Resources/Info.plist)
sdk=$(xcrun --sdk macosx --show-sdk-version)
build_args=(-c "$configuration" --sdk "$SDKROOT" --disable-automatic-resolution)
swift build "${build_args[@]}" -j "${JOBS:-5}" \
    -Xlinker -platform_version -Xlinker macos -Xlinker "$minimum" -Xlinker "$sdk"
bin=$(swift build "${build_args[@]}" --show-bin-path)

mkdir -p "$output"
stage=$(mktemp -d "$output/.noikos-package.XXXXXXXX")
lock="$output/.noikos-package.lock"
locked=false
published=false
cleanup() {
    if [[ -d "$stage/Previous.app" && $published == false ]]; then
        if [[ -e "$app" || -L "$app" ]] || ! mv -h "$stage/Previous.app" "$app"; then
            echo "The previous build is at $PWD/$stage/Previous.app." >&2
        fi
    fi
    if [[ $published == true || ! -d "$stage/Previous.app" ]]; then
        rm -rf "$stage"
    fi
    if [[ $locked == true ]]; then
        rmdir "$lock"
    fi
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM
contents="$stage/$name.app/Contents"
mkdir -p "$contents"/{MacOS,Resources,Frameworks}
cp Resources/Info.plist "$contents"
if [[ $configuration == debug ]]; then
    plutil -replace CFBundleIdentifier -string "$id" "$contents/Info.plist"
    plutil -replace CFBundleName -string "$name" "$contents/Info.plist"
    plutil -replace CFBundleDisplayName -string "$name" "$contents/Info.plist"
fi
exe="$contents/MacOS/NoikosDesktop"
cp "$bin/NoikosDesktop" "$exe"
renderer="$contents/MacOS/ChatTemplateRenderer"
cp "$bin/ChatTemplateRenderer" "$renderer"
codesign --force --sign "${SIGN_IDENTITY:--}" --timestamp=none "$renderer"
if codesign --display "$exe" 2>/dev/null; then codesign --remove-signature "$exe"; fi
# The package product comes with build-directory search paths, unnecessary in the standalone app.
while IFS= read -r path; do
    case "$path" in
        */PackageFrameworks|*/Xcode*.app/*|@loader_path) install_name_tool -delete_rpath "$path" "$exe" ;;
    esac
done < <(otool -l "$exe" | awk '/cmd LC_RPATH/{get=1; next} get && $1=="path" {sub(/^ +path /, ""); sub(/ \(offset .*$/, ""); print; get=0}')
framework="$contents/Frameworks/llama.framework"
ditto Vendor/llama.xcframework/macos-arm64_x86_64/llama.framework "$framework"
lipo "$framework/llama" -thin "$(uname -m)" -output "$stage/llama"
mv "$stage/llama" "$framework/Versions/A/llama"
cp Resources/Noikos.svg Resources/Noikos-Fur.png "$contents/Resources/"
ditto Vendor/Noikos/Skills/Bundled "$contents/Resources/Bundled"
# Desktop QR import uses a file picker instead of the phone camera.
sed -i '' -e 's/фото или камера/фото/' -e 's/с фото или камеры/с фото/' \
    "$contents/Resources/Bundled/qr/manifest.json" "$contents/Resources/Bundled/qr/skill.md"
sed -i '' 's/на одном телефоне/на одном Mac/g' "$contents/Resources/Bundled/quiz/"{manifest.json,skill.md,card.html}
ditto Vendor/Noikos/Licenses "$contents/Resources/Licenses"
cp LICENSE "$contents/Resources/Licenses/Noikos.txt"
cp .build/checkouts/swift-jinja/LICENSE "$contents/Resources/Licenses/SwiftJinja.txt"
cp .build/checkouts/swift-collections/LICENSE.txt "$contents/Resources/Licenses/SwiftCollections.txt"
cp PurismCore/LICENSE.txt "$contents/Resources/Licenses/PurismCore.txt"
cp Resources/Live2D/Arch/LICENSE.md "$contents/Resources/Licenses/Arch-chan.md"
ditto Resources/Live2D "$contents/Resources/Live2D"
ditto Resources/TinyASR "$contents/Resources/TinyASR"
ditto Resources/Defaults "$contents/Resources/Defaults"
mkdir "$contents/Resources/VoiceSilero"
cp Resources/VoiceSilero/worker.py Scripts/silero-bootstrap.sh "$contents/Resources/VoiceSilero/"
for library in libtinyasr.dylib libnoikos-gigaam.dylib; do
    cp -p "Vendor/VoiceASR/$library" "$contents/Frameworks/"
    codesign --force --sign "${SIGN_IDENTITY:--}" --timestamp=none "$contents/Frameworks/$library"
done
ditto Vendor/VoiceASR/GigaAMLicenses "$contents/Resources/Licenses/GigaAM"
ditto Vendor/VoicePiper "$contents/Resources/VoicePiper"
./Scripts/voices-sign.sh "$contents/Resources/VoicePiper"
mv "$contents/Resources/VoicePiper/Licenses" "$contents/Resources/Licenses/Piper"
cp Resources/TinyASR/*.txt "$contents/Resources/Licenses/"
if [[ -d "$bin/ZIPFoundation_ZIPFoundation.bundle" ]]; then
    ditto "$bin/ZIPFoundation_ZIPFoundation.bundle" "$contents/Resources/ZIPFoundation_ZIPFoundation.bundle"
fi
icons="$stage/AppIcon.iconset"
mkdir -p "$icons"
for n in 16 32 128 256 512; do
    sips -z "$n" "$n" Resources/AppIcon.png --out "$icons/icon_${n}x${n}.png" >/dev/null
    sips -z "$((n*2))" "$((n*2))" Resources/AppIcon.png --out "$icons/icon_${n}x${n}@2x.png" >/dev/null
done
iconutil -c icns "$icons" -o "$contents/Resources/AppIcon.icns"
codesign --force --sign "${SIGN_IDENTITY:--}" --timestamp=none "$framework"
codesign --force --sign "${SIGN_IDENTITY:--}" --timestamp=none "$stage/$name.app"
codesign --verify --deep --strict "$stage/$name.app"
"$exe" --validate-defaults
if ! mkdir "$lock" 2>/dev/null; then
    echo "Could not acquire the packaging lock at $PWD/$lock." >&2
    exit 1
fi
locked=true
check_destination
if [[ -d "$app" ]]; then
    mv -h "$app" "$stage/Previous.app"
fi
mv -h "$stage/$name.app" "$app"
published=true
echo "$PWD/$app"

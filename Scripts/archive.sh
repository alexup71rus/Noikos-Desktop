#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../dist"

app="Noikos Desktop.app"
version=$(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")
if [[ ! $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ || $(uname -m) != arm64 ]]; then
    echo "Expected a three-part version and an Apple Silicon Mac." >&2
    exit 1
fi
if [[ -n ${1:-} && $1 != "v$version" ]]; then
    echo "Tag $1 does not match app version v$version." >&2
    exit 1
fi

archive="Noikos-Desktop-$version-macOS-arm64.zip"
stage=$(mktemp -d .archive.XXXXXXXX)
trap 'rm -rf "$stage"' EXIT
ditto -c -k --keepParent --norsrc "$app" "$stage/$archive"
ditto -x -k "$stage/$archive" "$stage/check"
extracted="$stage/check/$app"
codesign --verify --deep --strict "$extracted"
exe="$extracted/Contents/MacOS/NoikosDesktop"
lipo -verify_arch arm64 "$exe"
"$exe" --validate-defaults
mv -f "$stage/$archive" "$archive"
shasum -a 256 "$archive" > "$archive.sha256"
echo "$PWD/$archive"

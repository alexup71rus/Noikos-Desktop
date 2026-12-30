#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
app="Noikos Desktop.app"
legacy="SuperGem Desktop.app"
id="com.khodyrev.supergemdesktop"
dest="$HOME/Applications"
if [[ $# == 1 && $1 == --system ]]; then
    dest=/Applications
elif [[ $# != 0 ]]; then
    echo "Usage: Scripts/install.sh [--system]" >&2
    exit 2
fi
source_app="dist/$app"

is_release() {
    local bundle=$1
    [[ -d "$bundle" && ! -L "$bundle" && ! -L "$bundle/Contents" && ! -L "$bundle/Contents/Info.plist" ]] &&
        [[ $(plutil -extract CFBundleIdentifier raw "$bundle/Contents/Info.plist" 2>/dev/null) == "$id" ]]
}
check_destination() {
    if [[ -e "$dest/$app" || -L "$dest/$app" ]] && ! is_release "$dest/$app"; then
        echo "Another application already uses $dest/$app." >&2
        exit 1
    fi
    if lsappinfo find bundleID="$id" | grep -q 'ASN:'; then
        echo "Quit Noikos Desktop before installing the update." >&2
        exit 1
    fi
}

codesign --verify --deep --strict "$source_app"
if ! is_release "$source_app"; then
    echo "Expected a release build." >&2
    exit 1
fi
check_destination
mkdir -p "$dest"
stage=$(mktemp -d "$dest/.noikos.XXXXXXXX")
published=false
cleanup() {
    if [[ $published == false ]]; then
        for previous in "$app" "$legacy"; do
            if [[ -d "$stage/old-$previous" ]]; then
                if [[ -e "$dest/$previous" || -L "$dest/$previous" ]] || ! mv -h "$stage/old-$previous" "$dest/$previous"; then
                    echo "The previous build is at $stage/old-$previous." >&2
                    return
                fi
            fi
        done
    fi
    rm -rf "$stage"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM
ditto "$source_app" "$stage/$app"
codesign --verify --deep --strict "$stage/$app"
check_destination
for previous in "$app" "$legacy"; do
    if is_release "$dest/$previous"; then
        mv -h "$dest/$previous" "$stage/old-$previous"
    fi
done
mv -h "$stage/$app" "$dest/$app"
published=true
echo "$dest/$app"

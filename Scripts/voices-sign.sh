#!/bin/bash
set -euo pipefail

directory=${1:?Pass the path to the Piper runtime directory}
for binary in "$directory"/*.dylib "$directory/piper"; do
    codesign --force --sign "${SIGN_IDENTITY:--}" --timestamp=none "$binary"
done

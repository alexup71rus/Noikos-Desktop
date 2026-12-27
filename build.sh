#!/bin/bash
set -euo pipefail
if (( $# != 0 )); then
    echo "Usage: $0" >&2
    exit 2
fi
cd "$(dirname "$0")"
exec ./Scripts/package.sh release

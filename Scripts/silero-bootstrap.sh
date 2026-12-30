#!/bin/bash
set -euo pipefail
umask 077

script_dir=$(cd "$(dirname "$0")" && pwd)
worker="$script_dir/worker.py"
if [[ ! -f "$worker" ]]; then worker="$script_dir/../Resources/VoiceSilero/worker.py"; fi
local_model=
if [[ $# -eq 2 && "$1" == --model ]]; then
    local_model=$2
elif [[ $# -ne 0 ]]; then
    echo "Usage: $0 [--model /path/to/v5_ru.pt]" >&2
    exit 2
fi
if [[ ! -f "$worker" ]]; then
    echo "Silero worker.py is missing." >&2
    exit 1
fi
if [[ "$(/usr/bin/uname -m)" != arm64 ]]; then
    echo "Silero requires a native Apple Silicon Mac." >&2
    exit 1
fi

root="${NOIKOS_SILERO_DIR:-${SUPERGEM_SILERO_DIR:-}}"
if [[ -z "$root" ]]; then
    data_root="$HOME/Library/Application Support/SuperGem Desktop"
    if [[ ! -d "$data_root" ]]; then data_root="$HOME/Library/Application Support/Noikos Desktop"; fi
    root="$data_root/Silero"
fi
runtime="$root/runtime-v1"
model_sha=7ba04d42340fe0398042eed2e0d12d62e23096d626b1b9feff4dcb1309197ab4
uv_version=0.9.9
uv_sha=737e1c2c4f97577aa7764141846e27de915eebb3b2a0f467451089a64824d2f7
python_version=3.12.12

check_sha() {
    local actual
    actual=$(/usr/bin/shasum -a 256 < "$1")
    [[ "${actual%% *}" == "$2" ]]
}
download() {
    /usr/bin/curl --fail --location --retry 2 --silent --show-error --connect-timeout 15 --max-time 300 \
        --proto '=https' --proto-redir '=https' "$1" -o "$2"
}

mkdir -p "$root"
lock="$root/.install-lock"
if ! /usr/bin/shlock -f "$lock" -p "$$"; then
    echo "Silero setup is already running." >&2
    exit 1
fi
stage=
cleanup() {
    if [[ -n "$stage" ]]; then rm -rf "$stage"; fi
    rm -f "$lock"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

if [[ -f "$runtime/.ready" && -x "$runtime/env/bin/python" && -f "$runtime/v5_ru.pt" ]] &&
    check_sha "$runtime/v5_ru.pt" "$model_sha"; then
    exit 0
fi
stage=$(mktemp -d "$root/.install.XXXXXXXX")
if [[ -n "$local_model" ]]; then
    cp "$local_model" "$stage/v5_ru.pt"
else
    echo "Загрузка голосов Silero…"
    download 'https://models.silero.ai/models/tts/ru/v5_ru.pt' "$stage/v5_ru.pt"
fi
if ! check_sha "$stage/v5_ru.pt" "$model_sha"; then
    echo "The Silero model does not match the pinned SHA-256." >&2
    exit 1
fi

uv_binary=$(command -v uv || true)
if [[ -z "$uv_binary" && -x "$HOME/.local/bin/uv" ]]; then uv_binary="$HOME/.local/bin/uv"; fi
if [[ -z "$uv_binary" || "$("$uv_binary" --version)" != "uv $uv_version "* ]]; then
    download "https://github.com/astral-sh/uv/releases/download/$uv_version/uv-aarch64-apple-darwin.tar.gz" "$stage/uv.tar.gz"
    if ! check_sha "$stage/uv.tar.gz" "$uv_sha"; then
        echo "The uv archive does not match the pinned SHA-256." >&2
        exit 1
    fi
    /usr/bin/tar -xzf "$stage/uv.tar.gz" -C "$stage"
    uv_binary="$stage/uv-aarch64-apple-darwin/uv"
fi

export UV_PYTHON_INSTALL_DIR="$root/python"
echo "Установка локального движка Silero…"
"$uv_binary" --no-config --native-tls python install "$python_version" --no-bin
"$uv_binary" --no-config venv --python "$python_version" --managed-python --relocatable "$stage/env"
# Tested wheel set for CPython 3.12 on Apple Silicon (macOS 15+).
cat > "$stage/requirements.txt" <<'WHEELS'
cmudict==1.1.3 --hash=sha256:e4d421341bf9fa774bcded8e7d6c5d73a1bf8f88edbe129207713850abac4995
filelock==4.7.0 --hash=sha256:4683ff145006a0a568ae9ebcacedab5b7c36974ff1852beb8d24eb543b68769b
fsspec==2026.9.0 --hash=sha256:8dd6e646e99ea382bd85f97a45e6b526a442d79423a7dc673f1e2756d05fcb5f
importlib-metadata==8.7.0 --hash=sha256:e5dd1551894c77868a30651cef00984d50e1002d06942a7101d34870c5f02afd
importlib-resources==6.5.2 --hash=sha256:789cfdc3ed28c78b67a06acb8126751ced69a3d5f79c095a98298cd8a760ccec
jinja2==3.1.6 --hash=sha256:85ece4451f492d0c13c5dd7c13a64681a86afae63a5f347908daf103ce6d2f67
markupsafe==3.0.4 --hash=sha256:0930db9bdc62d22944e10b066448bb65dc9abe9112880c7cab8da54db4284d5f
mpmath==1.3.0 --hash=sha256:a0b2b9fe80bbcd81a6647ff13108738cfb482d481d826cc0e02f5b35e5c88d2c
networkx==3.7 --hash=sha256:e3fd2c13a7814cee3746340d8d7f8598a67f16a58bf47fb7f8793fab6efca1b0
numpy==2.5.5 --hash=sha256:a3856a97e48ed8371c680fb04120b99fbcc29f2076ebe6dc3deb34f77947c5ca
scipy==1.18.1 --hash=sha256:7bbf207c4453ce1ad2e00b17313852b33310b83090c2311bdaf97f93c0380d12
setuptools==84.2.1 --hash=sha256:ca140b45d5325a9478f880e351484f62fef15f336462e449ca0c03c873d589c2
sympy==1.14.0 --hash=sha256:e091cc3e99d2141a0ba2847328f5479b05d94a6635cb96148ccb3f34671bd8f5
torch==2.16.0 --hash=sha256:c37a42e09e3cf742c4c17f7dd55bee2165025c4bc57162112e200f9dfa3f5af2
typing-extensions==4.16.0 --hash=sha256:481caa481374e813c1b176ada14e97f1f67a4539ce9cfeb3f350d78d6370c2e8
zipp==3.23.0 --hash=sha256:071652d6115ed432f5ce1d34c336c0adfd6a884660d1e9712a256d3d3bd4b14e
WHEELS
"$uv_binary" --no-config --native-tls pip install --python "$stage/env/bin/python" --no-deps --only-binary ':all:' \
    --default-index 'https://pypi.org/simple' --require-hashes -r "$stage/requirements.txt"

"$stage/env/bin/python" -I -B -u "$worker" --model "$stage/v5_ru.pt" --check
echo 'silero-v5-ru-1' > "$stage/.ready"
# Publish only the validated environment and model. Keep the prior runtime until
# the replacement is ready, so a failed download never breaks an installation.
mkdir "$stage/installed"
mv "$stage/env" "$stage/v5_ru.pt" "$stage/.ready" "$stage/installed/"
if [[ -d "$runtime" ]]; then mv "$runtime" "$stage/previous"; fi
if ! mv "$stage/installed" "$runtime"; then
    if [[ -d "$stage/previous" ]]; then mv "$stage/previous" "$runtime"; fi
    exit 1
fi
echo "Silero готов к работе."

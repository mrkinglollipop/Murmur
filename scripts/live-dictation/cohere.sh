#!/usr/bin/env bash
# Optional, bounded capability probe for disposable hosted Macs only.
set -euo pipefail
[[ ${RUNNER_ENVIRONMENT:-} == github-hosted && -n ${RUNNER_TEMP:-} ]]
source_dir=$1
data="$HOME/Library/Application Support/Voice"
test ! -e "$data"
root="$data/Cohere"
runtime="$root/runtime/hosted-ci"
mkdir -p "$runtime"
work=$(mktemp -d "$RUNNER_TEMP/cohere-probe.XXXXXX")
trap 'rm -rf "$work"' EXIT

# Use the application's exact runtime and model pins. Do not rely on
# preinstalled Python or any personal Hugging Face configuration.
read_pin() {
    sed -nE "s/.*static let $1 = \"([^\"]+)\".*/\1/p" "$source_dir/Sources/Voice/CohereEngine.swift"
}
version=$(read_pin pythonVersion)
tag=$(read_pin pythonBuildTag)
commit=$(read_pin mlxAudioCommit)
hashes=$(sed -nE 's/^[[:space:]]*sha256: "([0-9a-f]{64})".*/\1/p' "$source_dir/Sources/Voice/CohereEngine.swift")
read_model_pin() {
    sed -nE 's/.*case \.cohereTranscribe2Nano: return "([^"]+)".*/\1/p' "$source_dir/Sources/Voice/LocalModel.swift"
}
repo=$(read_model_pin | grep '^mlx-community/')
revision=$(read_model_pin | grep -E '^[0-9a-f]{40}$')

fetch() {
    curl -fsSL --max-time 60 --output "$work/$1" "$2"
    printf '%s  %s\n' "$3" "$work/$1" | shasum -a 256 --check
}
fetch python.tar.gz \
    "https://github.com/astral-sh/python-build-standalone/releases/download/$tag/cpython-$version+$tag-aarch64-apple-darwin-install_only_stripped.tar.gz" \
    "$(printf '%s\n' "$hashes" | sed -n '1p')"
fetch mlx-audio.tar.gz "https://codeload.github.com/Blaizzy/mlx-audio/tar.gz/$commit" \
    "$(printf '%s\n' "$hashes" | sed -n '2p')"
tar -xzf "$work/python.tar.gz" -C "$runtime"
"$runtime/python/bin/python3" -m venv "$runtime/venv"
python="$runtime/venv/bin/python3"
pip=("$python" -I -m pip --isolated install --disable-pip-version-check --no-input)
"${pip[@]}" --require-hashes --only-binary=:all: --no-deps -r "$source_dir/Resources/cohere_requirements.lock"
"${pip[@]}" --no-deps --no-build-isolation "$work/mlx-audio.tar.gz"
"$python" -I - <<'PY'
import mlx.core as mx
assert mx.metal.is_available(), "MLX cannot use the hosted GPU"
with mx.stream(mx.gpu):
    output = mx.ones((16, 16)) @ mx.ones((16, 16))
    assert output[0, 0].item() == 16
print("Hosted GPU passed an MLX matrix multiplication.")
PY
env HF_HOME="$root/hf" HF_HUB_CACHE="$root/hub" HF_HUB_DISABLE_IMPLICIT_TOKEN=1 HF_HUB_DISABLE_TELEMETRY=1 \
    "$python" -I "$source_dir/Resources/cohere_worker.py" download "$repo" "$revision" | tee "$work/download.log"
grep -Eq '"done"[[:space:]]*:[[:space:]]*true' "$work/download.log"
printf '%s' "$version-$tag-${commit:0:12}-l2" > "$runtime/.installed"

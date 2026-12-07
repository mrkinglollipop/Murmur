#!/usr/bin/env bash
# One-command setup for the Murmur server on an Apple Silicon Mac (macOS 14+).
# Usage: bash install.sh [--model <hf-repo>] [--host <ip>] [--port <n>]
set -euo pipefail
MODEL="mlx-community/cohere-transcribe-2.0-8bit"; HOST="0.0.0.0"; PORT=8790; KEEP=0
while [ $# -gt 0 ]; do case "$1" in
  --model) MODEL="$2"; shift 2;; --host) HOST="$2"; shift 2;; --port) PORT="$2"; shift 2;; --keep-warm) KEEP=1; shift;;
  *) echo "unknown arg $1"; exit 2;; esac; done
[ "$(uname -m)" = arm64 ] || { echo "Apple Silicon required"; exit 1; }
HERE="$(cd "$(dirname "$0")" && pwd)"
DIR="$HOME/.murmur-server"; LABEL="com.murmur.server"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
PY="${PYTHON:-python3}"
"$PY" -c 'import sys; sys.exit(sys.version_info < (3,11))' || {
  echo "Python 3.11+ required (found: $("$PY" --version 2>&1)). Install one (brew install python@3.12) or set PYTHON=/path/to/python3.12"; exit 1; }
mkdir -p "$DIR" "$HOME/Library/LaunchAgents"
"$PY" -m venv "$DIR/venv"
"$DIR/venv/bin/pip" install -q -r "$HERE/requirements.txt"
cp "$HERE/murmur_server.py" "$DIR/"
# Fetch the model now (not inside the first dictation) without loading it into memory.
(cd "$DIR" && MURMUR_MODEL="$MODEL" "$DIR/venv/bin/python" -c "
import murmur_server as m
from huggingface_hub import snapshot_download
snapshot_download(m.MODEL_REPO, revision=m.REVISION)
") 2>/dev/null || true
[ -s "$DIR/token" ] || { umask 077; openssl rand -hex 24 > "$DIR/token"; }
TOKEN="$(cat "$DIR/token")"
cat > "$PLIST" <<PL
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>Label</key><string>$LABEL</string>
<key>ProgramArguments</key><array><string>$DIR/venv/bin/python</string><string>$DIR/murmur_server.py</string></array>
<key>EnvironmentVariables</key><dict>
<key>MURMUR_MODEL</key><string>$MODEL</string><key>MURMUR_HOST</key><string>$HOST</string>
<key>MURMUR_PORT</key><string>$PORT</string><key>MURMUR_KEEP_WARM</key><string>$KEEP</string><key>MURMUR_TOKEN</key><string>$TOKEN</string></dict>
<key>RunAtLoad</key><true/><key>KeepAlive</key><true/>
<key>StandardOutPath</key><string>$DIR/server.log</string><key>StandardErrorPath</key><string>$DIR/server.log</string>
</dict></plist>
PL
launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
for _ in 1 2 3 4 5 6 7 8 9 10; do  # bootout is async; retry until the old job is gone
  launchctl bootstrap "gui/$(id -u)" "$PLIST" 2>/dev/null && break
  sleep 1
done
launchctl print "gui/$(id -u)/$LABEL" >/dev/null 2>&1 || { echo "launchd could not start the server"; exit 1; }
chmod 600 "$PLIST"
echo; echo "Murmur server starting (first run downloads the model; watch $DIR/server.log)."
echo "In Murmur: Settings -> My Mac Server"
echo "  Address: http://$(scutil --get LocalHostName 2>/dev/null || hostname).local:$PORT"
echo "  Token:   $TOKEN"

#!/usr/bin/env bash
# One-command setup for the Murmur server on an Apple Silicon Mac (macOS 14+).
# Usage: bash install.sh [--model <hf-repo>] [--host <ip>] [--port <n>] [--keep-warm]
#
# Prefer the Murmur app's "Share this Mac" (Settings -> My Mac Server): it
# pairs with a code and encrypts all traffic. This server speaks plain HTTP
# with a bearer token, so by default it listens on this Mac only. To reach it
# from another Mac, bind it to your Tailscale address (WireGuard encrypts it):
#   bash install.sh --host 100.x.y.z
# Binding a LAN or 0.0.0.0 address exposes the token and audio to anyone on
# that network (e.g. shared Wi-Fi) and needs --allow-plain-lan.
set -euo pipefail
umask 077   # token, plist and logs are readable by this user only
MODEL="mlx-community/cohere-transcribe-2.0-8bit"; HOST="127.0.0.1"; PORT=8790; KEEP=0; PLAIN_LAN=0
while [ $# -gt 0 ]; do case "$1" in
  --model) MODEL="$2"; shift 2;; --host) HOST="$2"; shift 2;; --port) PORT="$2"; shift 2;; --keep-warm) KEEP=1; shift;; --allow-plain-lan) PLAIN_LAN=1; shift;;
  *) echo "unknown arg $1"; exit 2;; esac; done
[ "$(uname -m)" = arm64 ] || { echo "Apple Silicon required"; exit 1; }
# A real dotted IPv4 inside 100.64.0.0/10 (Tailscale), not just a string that
# starts with "100.64". Those addresses are shared (CGNAT) space, so this only
# recognises the range; the app's Share this Mac is the encrypted option.
is_tailscale_ip() {
  [[ "$1" =~ ^100\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
  local o2=$((10#${BASH_REMATCH[1]})) o3=$((10#${BASH_REMATCH[2]})) o4=$((10#${BASH_REMATCH[3]}))
  [ "$o2" -ge 64 ] && [ "$o2" -le 127 ] && [ "$o3" -le 255 ] && [ "$o4" -le 255 ]
}
case "$HOST" in
  127.0.0.1|localhost|::1) ;;
  *) is_tailscale_ip "$HOST" || [ "$PLAIN_LAN" = 1 ] || { echo "Refusing --host $HOST: plain HTTP on a LAN exposes the token and audio. Use a Tailscale 100.x address, the Murmur app's Share this Mac, or add --allow-plain-lan if you accept that."; exit 2; };;
esac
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
# Fetch the model now (not inside the first dictation) without loading it into
# memory. A failed download stops the install with the real reason: carrying on
# would print a working-looking address for a server that has no model.
if ! (cd "$DIR" && MURMUR_MODEL="$MODEL" "$DIR/venv/bin/python" -c "
import murmur_server as m
from huggingface_hub import snapshot_download
snapshot_download(m.MODEL_REPO, revision=m.REVISION)
"); then
  echo "The model download failed (see the error above): $MODEL"
  echo "Check this Mac's internet connection and free disk space (the model is several GB), then run install.sh again; it picks up where it stopped."
  exit 1
fi
[ -s "$DIR/token" ] || openssl rand -hex 24 > "$DIR/token"
chmod 600 "$DIR/token"
TOKEN="$(cat "$DIR/token")"
touch "$DIR/server.log"; chmod 600 "$DIR/server.log"
rm -f "$PLIST"   # recreate under umask 077 so the token is never world-readable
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
chmod 600 "$PLIST"
BOOTSTRAPPED=0
for _ in 1 2 3 4 5 6 7 8 9 10; do  # bootout is async; retry until the old job is gone
  if launchctl bootstrap "gui/$(id -u)" "$PLIST" 2>/dev/null; then BOOTSTRAPPED=1; break; fi
  sleep 1
done
if [ "$BOOTSTRAPPED" != 1 ]; then
  echo "launchd refused to load the server ($PLIST). Run: launchctl bootstrap gui/$(id -u) $PLIST   to see why."
  exit 1
fi
# Don't claim success until the server really answers. /health needs no token
# and (unless --keep-warm) doesn't load the model, so this is quick.
case "$HOST" in 0.0.0.0|"") PROBE=127.0.0.1;; ::1) PROBE="[::1]";; *) PROBE="$HOST";; esac
# With --keep-warm the server loads the model before it answers, so allow longer.
WAIT=30; [ "$KEEP" = 1 ] && WAIT=240
UP=0
for _ in $(seq 1 "$WAIT"); do
  if curl -fsS --max-time 2 "http://$PROBE:$PORT/health" >/dev/null 2>&1; then UP=1; break; fi
  sleep 1
done
if [ "$UP" != 1 ]; then
  echo "The server was loaded but is not answering on $PROBE:$PORT. Last lines of $DIR/server.log:"
  tail -n 15 "$DIR/server.log" 2>/dev/null || true
  exit 1
fi
echo; echo "Murmur server is running. The model is downloaded; it loads on the first dictation."
echo "In Murmur: Settings -> My Mac Server -> Use another Mac -> Advanced: address and token"
case "$HOST" in
  ::1) echo "  Address: http://[::1]:$PORT  (this Mac only; see --host above to share it)";;
  127.0.0.1|localhost) echo "  Address: http://$HOST:$PORT  (this Mac only; see --host above to share it)";;
  100.*) echo "  Address: http://$HOST:$PORT  (Tailscale)";;
  *) echo "  Address: http://$(scutil --get LocalHostName 2>/dev/null || hostname).local:$PORT  (plain HTTP on your LAN)";;
esac
echo "  Token:   $TOKEN"

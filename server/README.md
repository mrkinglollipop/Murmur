# Murmur server (self-hosted, Terminal version)

**Most people don't need this folder.** The easy way is in the Murmur app:
on the server Mac, Settings → My Mac Server → **Share this Mac**; on the Mac
you dictate on, **Use another Mac**, pick it from the list and type the
6-digit code. No Terminal, no token. See "How it works and FAQ" in that card.

This folder is the advanced alternative for a Mac that won't run the Murmur
app. It runs the same model behind the same API.

## Requirements
Apple Silicon Mac, macOS 14+, Python 3.11+ (set `PYTHON=/path/to/python3.12` if your default is older), ~4 GB free RAM for the default
large model (`cohere-transcribe-2.0-8bit`, 2.6 GB on disk), `ffmpeg` optional
(otherwise macOS `afconvert` is used).

## Install
```bash
git clone https://github.com/mrkinglollipop/Murmur && cd Murmur/server
bash install.sh --host 100.x.y.z      # this Mac's Tailscale address (recommended)
bash install.sh                       # this Mac only (127.0.0.1)
bash install.sh --model mlx-community/cohere-transcribe-2.0-nano-8bit   # smaller
```
The script creates `~/.murmur-server`, installs a launchd agent that starts at
login and restarts on crash, and prints the **address** and **token**.
Re-running it updates in place and keeps your token.

## Connect Murmur
Settings -> My Mac Server -> Use another Mac -> Advanced: address and token.
Enter both, then Save and test.

## Memory
By default the model loads on the first request (a couple of seconds) and is
freed 20 s after the last one, so an idle server uses almost no RAM. Pass
`--keep-warm` to install.sh to keep it loaded for instant responses.

## Security
The server checks the bearer token before reading any upload, caps uploads at
50 MB, and refuses to start on a network address without a token. It speaks
**plain HTTP**, so the token and audio are readable by anyone on the same
network. install.sh therefore listens on 127.0.0.1 unless you give it a
Tailscale address (`--host 100.x.y.z`, encrypted by WireGuard); a LAN or
0.0.0.0 address needs `--allow-plain-lan`. The token file, launchd plist and
log are created owner-only (umask 077). For a LAN, use the Murmur app's Share
this Mac instead: it encrypts every request with a per-Mac key from pairing.

## Timeouts
A request waits up to 30 s for the transcription ahead of it (then `503 server busy`),
and a transcription gets 90 s (then `504`). A decode that is still stuck 60 s
after that makes the server exit so launchd starts a fresh one. Tune with
`MURMUR_QUEUE_TIMEOUT`, `MURMUR_INFERENCE_TIMEOUT` and `MURMUR_HUNG_EXIT_SECONDS`.
`GET /v1/check` includes `model_ready` (the model files are on this Mac), which
Murmur's Diagnose reads.

## Tests
`pip install fastapi httpx python-multipart pytest` then
`python -m pytest server/test_murmur_server.py` and
`bash server/test-install-helpers.sh` (both run without MLX or a model).

## API
`POST /v1/audio/transcriptions` (multipart: `file`, optional `language`,
`transcript_mode` = `clean`|`verbatim`) returns `{"text": ...}`. `GET /health`.
One transcription runs at a time (greedy decoding, no batching).

## Operate
Logs: `~/.murmur-server/server.log` (every line is timestamped). Stop: `launchctl bootout gui/$(id -u)/com.murmur.server`.

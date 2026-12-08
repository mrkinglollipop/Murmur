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
bash install.sh                       # large model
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
The server checks the bearer token before reading any upload, caps uploads at 50 MB, and refuses to start on a network address without a token. It speaks
plain HTTP: keep it on your LAN, or put it behind Tailscale or a reverse proxy
with TLS before exposing it anywhere else. Use `--host 127.0.0.1` for local only.

## API
`POST /v1/audio/transcriptions` (multipart: `file`, optional `language`,
`transcript_mode` = `clean`|`verbatim`) returns `{"text": ...}`. `GET /health`.
One transcription runs at a time (greedy decoding, no batching).

## Operate
Logs: `~/.murmur-server/server.log` (every line is timestamped). Stop: `launchctl bootout gui/$(id -u)/com.murmur.server`.

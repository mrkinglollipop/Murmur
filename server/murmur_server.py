#!/usr/bin/env python3
"""Murmur self-hosted transcription server.

Runs the Cohere Transcribe 2 model (MLX) on an Apple Silicon Mac and serves it
over an OpenAI-compatible endpoint, so Murmur on any of your devices can use it
(Settings -> My Mac Server). Setup: see server/README.md.

  POST /v1/audio/transcriptions   multipart: file, language (optional)
  GET  /v1/check                  authenticated ping (Murmur's Test button)
  GET  /health                    liveness
"""
import asyncio
import gc
import logging
import os
import secrets
import shutil
import subprocess
import sys
import tempfile
import time

from fastapi import Depends, FastAPI, File, Form, HTTPException, UploadFile
from fastapi.responses import JSONResponse
from fastapi.security import HTTPAuthorizationCredentials, HTTPBearer

MODEL_REPO = os.environ.get("MURMUR_MODEL", "mlx-community/cohere-transcribe-2.0-8bit")
# Exact Hugging Face commits (same pins as the Murmur app, LocalModel.cohereRevision).
PINNED_REVISIONS = {
    "mlx-community/cohere-transcribe-2.0-8bit": "062c60e1cbad7fdb2591235b569fb8ba6b709f8b",
    "mlx-community/cohere-transcribe-2.0-nano-8bit": "a672c2ff33b580749bd81473b4526a1a0b021e9f",
}
REVISION = os.environ.get("MURMUR_REVISION") or PINNED_REVISIONS.get(MODEL_REPO)
TOKEN = os.environ.get("MURMUR_TOKEN", "")
HOST = os.environ.get("MURMUR_HOST", "127.0.0.1")
PORT = int(os.environ.get("MURMUR_PORT", "8790"))
# Memory policy: the model is loaded on the first request and freed this many
# seconds after the last one. MURMUR_KEEP_WARM=1 keeps it resident instead.
KEEP_WARM = os.environ.get("MURMUR_KEEP_WARM", "0") == "1"
IDLE_UNLOAD_SECONDS = float(os.environ.get("MURMUR_IDLE_UNLOAD_SECONDS", "20"))
MAX_BYTES = int(os.environ.get("MURMUR_MAX_BYTES", str(50 * 1024 * 1024)))
PROTECTED = ("/v1/audio/transcriptions", "/v1/check")

# Every line in server.log gets a local timestamp, so problems can be matched
# to the dictation that hit them. Same format for our lines and uvicorn's.
LOG_FORMAT = "%(asctime)s %(levelname)s %(message)s"
LOG_DATEFMT = "%Y-%m-%d %H:%M:%S"
logging.basicConfig(level=logging.INFO, format=LOG_FORMAT, datefmt=LOG_DATEFMT, stream=sys.stderr)
log = logging.getLogger("murmur")
UVICORN_LOG_CONFIG = {
    "version": 1,
    "disable_existing_loggers": False,
    "formatters": {"ts": {"format": LOG_FORMAT, "datefmt": LOG_DATEFMT}},
    "handlers": {"err": {"class": "logging.StreamHandler", "formatter": "ts", "stream": "ext://sys.stderr"}},
    "loggers": {
        "uvicorn": {"handlers": ["err"], "level": "INFO", "propagate": False},
        "uvicorn.error": {"handlers": ["err"], "level": "INFO", "propagate": False},
        "uvicorn.access": {"handlers": ["err"], "level": "INFO", "propagate": False},
    },
}

app = FastAPI(title="Murmur server")
bearer = HTTPBearer(auto_error=False)
_model = None
_snapshot = None
_last_used = 0.0
_lock = asyncio.Lock()  # greedy decoding, no batching: one transcription at a time


def _token_ok(presented: str) -> bool:
    return secrets.compare_digest(presented.encode(), TOKEN.encode())


class EarlyGuard:
    """Raw ASGI middleware: authenticates and size-limits BEFORE any body is
    parsed, so unauthenticated clients can't make the server spool uploads."""

    def __init__(self, inner):
        self.inner = inner

    async def __call__(self, scope, receive, send):
        if scope["type"] != "http" or scope["path"] not in PROTECTED:
            return await self.inner(scope, receive, send)
        headers = {k.lower(): v for k, v in scope["headers"]}
        if TOKEN:
            auth = headers.get(b"authorization", b"").decode("latin-1")
            if not auth.lower().startswith("bearer ") or not _token_ok(auth[7:].strip()):
                return await self._reject(send, 401, "invalid token")
        length = headers.get(b"content-length")
        if length and length.isdigit() and int(length) > MAX_BYTES:
            return await self._reject(send, 413, "upload too large")
        seen = 0

        async def limited_receive():
            nonlocal seen
            msg = await receive()
            if msg["type"] == "http.request":
                seen += len(msg.get("body", b""))
                if seen > MAX_BYTES:
                    raise HTTPException(status_code=413, detail="upload too large")
            return msg

        try:
            await self.inner(scope, limited_receive, send)
        except HTTPException:
            await self._reject(send, 413, "upload too large")

    @staticmethod
    async def _reject(send, status, detail):
        await JSONResponse({"detail": detail}, status_code=status)({"type": "http"}, None, send)


app.add_middleware(EarlyGuard)


def _load():
    global _model, _snapshot
    if _model is None:
        from mlx_audio.stt import load
        source = MODEL_REPO
        if REVISION:  # load the pinned snapshot, not whatever `main` is today
            from huggingface_hub import snapshot_download
            if _snapshot is None:
                try:  # offline after the first download: no HF round trip per cold load
                    _snapshot = snapshot_download(MODEL_REPO, revision=REVISION, local_files_only=True)
                except Exception:
                    _snapshot = snapshot_download(MODEL_REPO, revision=REVISION)
            source = _snapshot
        t0 = time.time()
        _model = load(source)
        log.info("model loaded in %.1f s", time.time() - t0)
    return _model


def _unload():
    """Drop the model and give the Metal buffers back to the OS."""
    global _model
    _model = None
    gc.collect()
    try:
        import mlx.core as mx
        mx.clear_cache()
    except Exception:
        pass


async def _reaper():
    while True:
        await asyncio.sleep(max(1.0, IDLE_UNLOAD_SECONDS / 4))
        if _model is not None and not _lock.locked() \
                and time.time() - _last_used > IDLE_UNLOAD_SECONDS:
            async with _lock:
                if time.time() - _last_used > IDLE_UNLOAD_SECONDS:
                    _unload()
                    log.info("model unloaded after %.0f s idle", IDLE_UNLOAD_SECONDS)


@app.on_event("startup")
async def startup():
    if KEEP_WARM:
        await asyncio.get_running_loop().run_in_executor(None, _load)
    else:
        asyncio.create_task(_reaper())


def check_auth(cred: HTTPAuthorizationCredentials | None = Depends(bearer)):
    # Defense in depth: EarlyGuard already rejected bad tokens.
    if TOKEN and (cred is None or not _token_ok(cred.credentials)):
        raise HTTPException(status_code=401, detail="invalid token")


@app.get("/health")
async def health():
    return {"ok": True}


@app.get("/v1/check", dependencies=[Depends(check_auth)])
async def check():
    """Authenticated ping: lets Murmur's Test button verify the token."""
    return {"ok": True, "model": MODEL_REPO, "loaded": _model is not None, "keep_warm": KEEP_WARM}


def _to_wav16k(src: str, dst: str) -> str:
    """Convert to 16 kHz mono WAV (Murmur sends WAV/CAF; the model wants 16k mono)."""
    ff = shutil.which("ffmpeg")
    if ff:
        cmd = [ff, "-y", "-loglevel", "error", "-protocol_whitelist", "file",
               "-i", src, "-ac", "1", "-ar", "16000", dst]
    else:
        cmd = ["/usr/bin/afconvert", "-f", "WAVE", "-d", "LEI16@16000", "-c", "1", src, dst]
    subprocess.run(cmd, check=True, timeout=60, capture_output=True)
    return dst


def _transcribe(path: str, language: str, mode: str) -> str:
    return _load().generate(path, language=language, transcript_mode=mode).text.strip()


@app.post("/v1/audio/transcriptions", dependencies=[Depends(check_auth)])
async def transcriptions(
    file: UploadFile = File(...),
    language: str = Form("auto"),
    transcript_mode: str = Form("clean"),
    model: str = Form(""),  # accepted for OpenAI compatibility; the server's model is fixed
):
    data = await file.read(MAX_BYTES + 1)
    if not data or len(data) > MAX_BYTES:
        raise HTTPException(status_code=413 if data else 400, detail="bad audio size")
    if transcript_mode not in ("clean", "verbatim"):
        raise HTTPException(status_code=400, detail="transcript_mode must be clean or verbatim")
    global _last_used
    with tempfile.TemporaryDirectory(prefix="murmur-") as tmp:
        src = os.path.join(tmp, "in" + os.path.splitext(file.filename or "a.wav")[1][:8])
        with open(src, "wb") as f:
            f.write(data)
        try:
            wav = await asyncio.to_thread(_to_wav16k, src, os.path.join(tmp, "out.wav"))
        except (subprocess.SubprocessError, OSError) as e:
            log.warning("decode failed: %s", e)
            raise HTTPException(status_code=415, detail="could not decode audio")
        t0 = time.time()
        async with _lock:
            try:
                text = await asyncio.get_running_loop().run_in_executor(
                    None, _transcribe, wav, language or "auto", transcript_mode)
            finally:
                _last_used = time.time()
    ms = int((time.time() - t0) * 1000)
    log.info("transcribed %d words in %d ms", len(text.split()), ms)
    return {"text": text, "duration_ms": ms}


if __name__ == "__main__":
    if not TOKEN and HOST not in ("127.0.0.1", "localhost", "::1"):
        sys.exit("Refusing to listen on a network address without MURMUR_TOKEN set.")
    import uvicorn
    log.info("Murmur server starting on %s:%s (model %s, keep warm %s)", HOST, PORT, MODEL_REPO, KEEP_WARM)
    uvicorn.run(app, host=HOST, port=PORT, log_config=UVICORN_LOG_CONFIG)

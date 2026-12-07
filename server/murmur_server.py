#!/usr/bin/env python3
"""Murmur self-hosted transcription server.

Runs the Cohere Transcribe 2 model (MLX) on an Apple Silicon Mac and serves it
over an OpenAI-compatible endpoint, so Murmur on any of your devices can use it
(Settings -> Server). Setup: see server/README.md.

  POST /v1/audio/transcriptions   multipart: file, language (optional)
  GET  /health                    liveness + loaded model
"""
import asyncio
import os
import secrets
import shutil
import subprocess
import tempfile
import time

from fastapi import Depends, FastAPI, File, Form, HTTPException, UploadFile
from fastapi.security import HTTPAuthorizationCredentials, HTTPBearer

MODEL_REPO = os.environ.get("MURMUR_MODEL", "mlx-community/cohere-transcribe-2.0-8bit")
# Exact Hugging Face commits (same pins as the Murmur app, LocalModel.cohereRevision).
PINNED_REVISIONS = {
    "mlx-community/cohere-transcribe-2.0-8bit": "062c60e1cbad7fdb2591235b569fb8ba6b709f8b",
    "mlx-community/cohere-transcribe-2.0-nano-8bit": "a672c2ff33b580749bd81473b4526a1a0b021e9f",
}
REVISION = os.environ.get("MURMUR_REVISION") or PINNED_REVISIONS.get(MODEL_REPO)
TOKEN = os.environ.get("MURMUR_TOKEN", "")
# Memory policy: the model is loaded on the first request and freed this many
# seconds after the last one. MURMUR_KEEP_WARM=1 keeps it resident instead.
KEEP_WARM = os.environ.get("MURMUR_KEEP_WARM", "0") == "1"
IDLE_UNLOAD_SECONDS = float(os.environ.get("MURMUR_IDLE_UNLOAD_SECONDS", "20"))
MAX_BYTES = int(os.environ.get("MURMUR_MAX_BYTES", str(50 * 1024 * 1024)))

app = FastAPI(title="Murmur server")
bearer = HTTPBearer(auto_error=False)
_model = None
_last_used = 0.0
_lock = asyncio.Lock()  # greedy decoding, no batching: one transcription at a time


def _load():
    global _model
    if _model is None:
        from mlx_audio.stt import load
        source = MODEL_REPO
        if REVISION:  # load the pinned snapshot, not whatever `main` is today
            from huggingface_hub import snapshot_download
            source = snapshot_download(MODEL_REPO, revision=REVISION)
        _model = load(source)
    return _model


def check_auth(cred: HTTPAuthorizationCredentials | None = Depends(bearer)):
    if not TOKEN:
        return
    if cred is None or not secrets.compare_digest(cred.credentials, TOKEN):
        raise HTTPException(status_code=401, detail="invalid token")


def _unload():
    """Drop the model and give the Metal buffers back to the OS."""
    global _model
    _model = None
    import gc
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


@app.on_event("startup")
async def startup():
    if KEEP_WARM:
        await asyncio.get_running_loop().run_in_executor(None, _load)
    else:
        asyncio.create_task(_reaper())


@app.get("/health")
async def health():
    return {"ok": True, "model": MODEL_REPO, "auth": bool(TOKEN), "loaded": _model is not None,
            "keep_warm": KEEP_WARM}


@app.get("/v1/check", dependencies=[Depends(check_auth)])
async def check():
    """Authenticated ping: lets Murmur's Test button verify the token."""
    return {"ok": True}


def _to_wav16k(src: str, dst: str) -> str:
    """Convert to 16 kHz mono WAV (Murmur sends CAF/WAV; the model wants 16k mono)."""
    ff = shutil.which("ffmpeg")
    if ff:
        cmd = [ff, "-y", "-loglevel", "error", "-i", src, "-ac", "1", "-ar", "16000", dst]
    else:
        cmd = ["/usr/bin/afconvert", "-f", "WAVE", "-d", "LEI16@16000", "-c", "1", src, dst]
    subprocess.run(cmd, check=True, timeout=60)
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
    data = await file.read()
    if not data or len(data) > MAX_BYTES:
        raise HTTPException(status_code=413 if data else 400, detail="bad audio size")
    if transcript_mode not in ("clean", "verbatim"):
        raise HTTPException(status_code=400, detail="transcript_mode must be clean or verbatim")
    with tempfile.TemporaryDirectory(prefix="murmur-") as tmp:
        src = os.path.join(tmp, "in" + os.path.splitext(file.filename or "a.wav")[1])
        with open(src, "wb") as f:
            f.write(data)
        try:
            wav = _to_wav16k(src, os.path.join(tmp, "out.wav"))
        except (subprocess.SubprocessError, OSError) as e:
            raise HTTPException(status_code=415, detail=f"could not decode audio: {e}")
        t0 = time.time()
        async with _lock:
            try:
                text = await asyncio.get_running_loop().run_in_executor(
                    None, _transcribe, wav, language or "auto", transcript_mode)
            finally:
                global _last_used
                _last_used = time.time()
    return {"text": text, "duration_ms": int((time.time() - t0) * 1000)}


if __name__ == "__main__":
    import uvicorn
    uvicorn.run(app, host=os.environ.get("MURMUR_HOST", "127.0.0.1"),
                port=int(os.environ.get("MURMUR_PORT", "8790")))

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
TOKEN = os.environ.get("MURMUR_TOKEN", "")
MAX_BYTES = int(os.environ.get("MURMUR_MAX_BYTES", str(50 * 1024 * 1024)))

app = FastAPI(title="Murmur server")
bearer = HTTPBearer(auto_error=False)
_model = None
_lock = asyncio.Lock()  # greedy decoding, no batching: one transcription at a time


def _load():
    global _model
    if _model is None:
        from mlx_audio.stt import load
        _model = load(MODEL_REPO)
    return _model


def check_auth(cred: HTTPAuthorizationCredentials | None = Depends(bearer)):
    if not TOKEN:
        return
    if cred is None or not secrets.compare_digest(cred.credentials, TOKEN):
        raise HTTPException(status_code=401, detail="invalid token")


@app.on_event("startup")
async def warm():
    await asyncio.get_running_loop().run_in_executor(None, _load)


@app.get("/health")
async def health():
    return {"ok": True, "model": MODEL_REPO, "auth": bool(TOKEN)}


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
            text = await asyncio.get_running_loop().run_in_executor(
                None, _transcribe, wav, language or "auto", transcript_mode)
    return {"text": text, "duration_ms": int((time.time() - t0) * 1000)}


if __name__ == "__main__":
    import uvicorn
    uvicorn.run(app, host=os.environ.get("MURMUR_HOST", "127.0.0.1"),
                port=int(os.environ.get("MURMUR_PORT", "8787")))

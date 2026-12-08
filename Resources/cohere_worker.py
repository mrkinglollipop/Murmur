#!/usr/bin/env python3
"""
cohere_worker.py — Cohere Transcribe 2 (MLX) worker for Murmur.

Two modes, both driven by the Swift `CohereEngine` / `ModelManager`:

  cohere_worker.py serve
      Long-lived worker. Reads one JSON request per line on stdin and writes
      one JSON reply per line on stdout. The model stays loaded between
      dictations so only the first hold after launch pays the load cost.

        {"id": 1, "op": "load", "repo": "mlx-community/cohere-transcribe-2.0-nano-8bit"}
        {"id": 2, "op": "transcribe", "audio": "/path/clip.caf",
         "language": "en" | "auto", "mode": "clean" | "verbatim"}
        {"id": 3, "op": "unload"}
        {"id": 4, "op": "ping"}

      Replies echo the id: {"id": 2, "ok": true, "text": "..."} or
      {"id": 2, "ok": false, "error": "..."}. A {"event": "ready"} line is
      written once the interpreter and mlx-audio imports succeed.

  cohere_worker.py download <repo> [revision]
      One-shot snapshot download into $HF_HUB_CACHE, printing
      {"progress": 0.0-1.0} lines and a final {"done": true} (or
      {"error": "..."} with a non-zero exit).

stdout is the protocol channel and nothing else: the real stdout is duplicated
for protocol use and fd 1 is pointed at stderr, so stray prints from
libraries cannot corrupt a reply. All logging goes to stderr.

Requires (installed by Murmur into its private venv):
    mlx-audio, pinned to a commit that contains Cohere Transcribe 2 support
    (Blaizzy/mlx-audio PR #1281).
"""

from __future__ import annotations

import json
import os
import subprocess
import sys
import tempfile
import threading
import time
import wave
from pathlib import Path

# Protocol channel = a private dup of the original stdout.
_proto = os.fdopen(os.dup(1), "w", buffering=1, encoding="utf-8")
os.dup2(2, 1)
sys.stdout = sys.stderr

SUPPORTED_LANGUAGES = {
    "ar", "de", "el", "en", "es", "fr", "it", "ja", "ko", "nl", "pl", "pt", "vi", "zh",
}


_emit_lock = threading.Lock()


def emit(obj: dict) -> None:
    # snapshot_download reports progress from several threads at once; keep
    # each protocol line whole.
    with _emit_lock:
        _proto.write(json.dumps(obj, ensure_ascii=False) + "\n")
        _proto.flush()


def log(msg: str) -> None:
    print(msg, file=sys.stderr, flush=True)


# MARK: - Audio

def to_wav(audio_path: Path) -> "tuple[Path, bool]":
    """Return a 16 kHz mono 16-bit WAV for `audio_path`.

    Murmur records CoreAudio (.caf). Convert with the OS-provided afconvert
    rather than depending on ffmpeg. Returns (path, is_temporary).
    """
    if audio_path.suffix.lower() == ".wav":
        return audio_path, False
    fd, tmp = tempfile.mkstemp(suffix=".wav", prefix="cohere_")
    os.close(fd)
    out = Path(tmp)
    try:
        subprocess.run(
            ["/usr/bin/afconvert", "-f", "WAVE", "-d", "LEI16@16000", "-c", "1", str(audio_path), str(out)],
            check=True,
            capture_output=True,
            text=True,
        )
    except subprocess.CalledProcessError as exc:
        out.unlink(missing_ok=True)
        raise RuntimeError(f"afconvert failed (exit {exc.returncode}): {exc.stderr.strip()}") from exc
    except FileNotFoundError as exc:
        out.unlink(missing_ok=True)
        raise RuntimeError("afconvert not found — Murmur's Cohere engine requires macOS.") from exc
    return out, True


def write_silence(seconds: float = 1.0) -> Path:
    fd, tmp = tempfile.mkstemp(suffix=".wav", prefix="cohere_warm_")
    os.close(fd)
    with wave.open(tmp, "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(16000)
        w.writeframes(b"\x00\x00" * int(16000 * seconds))
    return Path(tmp)


# MARK: - Worker

class Worker:
    def __init__(self) -> None:
        self.model = None
        self.repo = None

    def load(self, repo: str) -> dict:
        if self.model is not None and self.repo == repo:
            return {"loaded": True, "cached": True}
        self.model = None
        self.repo = None
        from mlx_audio.stt import load  # type: ignore[import]

        started = time.time()
        log(f"Loading {repo}…")
        self.model = load(repo)
        self.repo = repo
        # One throwaway decode compiles the MLX graph so the first real
        # dictation is not the slow one. Failure here is non-fatal.
        warm = write_silence()
        try:
            self.model.generate(str(warm), language="en", transcript_mode="clean")
        except Exception as exc:  # noqa: BLE001
            log(f"Warm-up decode failed (ignored): {exc}")
        finally:
            warm.unlink(missing_ok=True)
        log(f"Loaded {repo} in {time.time() - started:.1f}s")
        return {"loaded": True, "cached": False}

    def transcribe(self, audio: str, language: str, mode: str) -> dict:
        if self.model is None:
            raise RuntimeError("model not loaded")
        path = Path(audio)
        if not path.exists():
            raise RuntimeError(f"Audio file not found: {path}")
        lang = (language or "auto").lower()
        if lang != "auto" and lang not in SUPPORTED_LANGUAGES:
            lang = "auto"
        if mode not in ("clean", "verbatim"):
            mode = "clean"
        wav, temporary = to_wav(path)
        try:
            result = self.model.generate(str(wav), language=lang, transcript_mode=mode)
            text = result.text if hasattr(result, "text") else str(result)
        finally:
            if temporary:
                wav.unlink(missing_ok=True)
        return {"text": (text or "").strip()}

    def unload(self) -> dict:
        self.model = None
        self.repo = None
        try:
            import mlx.core as mx  # type: ignore[import]

            mx.clear_cache()
        except Exception:  # noqa: BLE001
            pass
        return {"unloaded": True}


def serve() -> None:
    try:
        import mlx_audio  # noqa: F401  # type: ignore[import]
    except ImportError as exc:
        emit({"event": "fatal", "error": f"mlx-audio is not installed: {exc}"})
        sys.exit(1)

    worker = Worker()
    emit({"event": "ready"})
    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        try:
            req = json.loads(line)
            rid = req.get("id")
            op = req.get("op")
        except (ValueError, AttributeError):
            emit({"ok": False, "error": "malformed request"})
            continue
        try:
            if op == "ping":
                reply = {}
            elif op == "load":
                reply = worker.load(str(req["repo"]))
            elif op == "transcribe":
                reply = worker.transcribe(
                    str(req["audio"]), str(req.get("language", "auto")), str(req.get("mode", "clean"))
                )
            elif op == "unload":
                reply = worker.unload()
            elif op == "quit":
                emit({"id": rid, "ok": True})
                return
            else:
                raise RuntimeError(f"unknown op {op!r}")
            emit({"id": rid, "ok": True, **reply})
        except Exception as exc:  # noqa: BLE001
            log(f"{op} failed: {exc}")
            emit({"id": rid, "ok": False, "error": str(exc)})


# MARK: - Download

def download(repo: str, revision: str | None = None) -> None:
    try:
        from huggingface_hub import HfApi, snapshot_download  # type: ignore[import]
        from tqdm.auto import tqdm  # type: ignore[import]
    except ImportError as exc:
        emit({"error": f"huggingface_hub is not installed: {exc}"})
        sys.exit(1)

    try:
        info = HfApi().model_info(repo, revision=revision, files_metadata=True)
        total = sum((s.size or 0) for s in info.siblings)
    except Exception as exc:  # noqa: BLE001
        emit({"error": f"Could not reach Hugging Face for {repo}: {exc}"})
        sys.exit(1)

    state = {"done": 0, "last": -1.0}

    class Progress(tqdm):  # type: ignore[misc]
        def __init__(self, *args, **kwargs):
            kwargs.pop("name", None)
            super().__init__(*args, **kwargs)

        def update(self, n=1):
            result = super().update(n)
            if getattr(self, "unit", "") == "B" and total > 0:
                state["done"] += n or 0
                fraction = min(state["done"] / total, 0.999)
                if fraction - state["last"] >= 0.005:
                    state["last"] = fraction
                    emit({"progress": round(fraction, 4)})
            return result

    try:
        emit({"progress": 0.0})
        snapshot_download(
            repo_id=repo,
            revision=revision,
            # Weights, config and tokenizer only: never executable repo files.
            allow_patterns=["*.json", "*.safetensors", "*.jinja", "*.model"],
            tqdm_class=Progress,
        )
        if revision:
            # Offline loads resolve "main" through refs/main; point it at the
            # pinned commit so the pinned snapshot is what gets loaded.
            ref = Path(os.environ.get("HF_HUB_CACHE", "")) / ("models--" + repo.replace("/", "--")) / "refs" / "main"
            ref.parent.mkdir(parents=True, exist_ok=True)
            ref.write_text(revision)
    except Exception as exc:  # noqa: BLE001
        emit({"error": f"Download failed: {exc}"})
        sys.exit(1)
    emit({"progress": 1.0})
    emit({"done": True})


def main() -> None:
    try:
        os.setpgid(0, 0)
    except OSError:
        pass  # Parent may already have established the same owned group.

    if len(sys.argv) >= 2 and sys.argv[1] == "serve":
        serve()
    elif len(sys.argv) >= 3 and sys.argv[1] == "download":
        download(sys.argv[2], sys.argv[3] if len(sys.argv) > 3 and sys.argv[3] else None)
    else:
        print("Usage: cohere_worker.py serve | download <repo> [revision]", file=sys.stderr)
        sys.exit(2)


if __name__ == "__main__":
    main()

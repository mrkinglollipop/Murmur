"""Offline tests for murmur_server.py (no model, no MLX). Run from server/:

    pip install fastapi httpx python-multipart pytest
    python -m pytest test_murmur_server.py
"""
import asyncio
import threading
import time

import httpx
import pytest

import murmur_server as m


@pytest.fixture(autouse=True)
def fresh(monkeypatch):
    monkeypatch.setattr(m, "TOKEN", "")
    monkeypatch.setattr(m, "_lock", asyncio.Lock())
    monkeypatch.setattr(m, "_model", None)
    monkeypatch.setattr(m, "_to_wav16k", lambda src, dst: src)
    monkeypatch.setattr(m, "QUEUE_TIMEOUT", 0.2)
    monkeypatch.setattr(m, "INFERENCE_TIMEOUT", 0.2)
    monkeypatch.setattr(m, "HUNG_EXIT_SECONDS", 30.0)


def client():
    return httpx.AsyncClient(transport=httpx.ASGITransport(app=m.app), base_url="http://t")


async def post(c):
    return await c.post("/v1/audio/transcriptions", files={"file": ("a.wav", b"RIFFdata")})


def test_check_reports_model_ready_from_the_cache(monkeypatch):
    async def go(cached):
        monkeypatch.setattr(m, "_model_cached", lambda: cached)
        async with client() as c:
            return (await c.get("/v1/check")).json()

    assert asyncio.run(go(True))["model_ready"] is True
    assert asyncio.run(go(False))["model_ready"] is False


def test_loaded_model_counts_as_ready(monkeypatch):
    monkeypatch.setattr(m, "_model", object())
    monkeypatch.setattr(m, "_model_cached", lambda: False)

    async def go():
        async with client() as c:
            return (await c.get("/v1/check")).json()

    assert asyncio.run(go())["model_ready"] is True


def test_normal_request_returns_text(monkeypatch):
    monkeypatch.setattr(m, "_transcribe", lambda wav, lang, mode: "hello")

    async def go():
        async with client() as c:
            return await post(c)

    r = asyncio.run(go())
    assert r.status_code == 200 and r.json()["text"] == "hello"


def test_stuck_decode_times_out_and_the_lock_is_held_until_it_ends(monkeypatch):
    release = threading.Event()
    calls = []

    def slow(wav, lang, mode):
        calls.append(1)
        release.wait(5)
        return "late"

    monkeypatch.setattr(m, "_transcribe", slow)

    async def go():
        async with client() as c:
            first = await post(c)            # exceeds INFERENCE_TIMEOUT
            second = await post(c)           # the stuck decode still holds the lock
            assert m._lock.locked()
            release.set()
            for _ in range(50):              # thread finishes -> lock released
                if not m._lock.locked():
                    break
                await asyncio.sleep(0.02)
            monkeypatch.setattr(m, "_transcribe", lambda w, l, mo: "fresh")
            third = await post(c)
            return first, second, third

    first, second, third = asyncio.run(go())
    assert first.status_code == 504
    assert second.status_code == 429 and second.headers.get("retry-after")
    assert third.status_code == 200 and third.json()["text"] == "fresh"
    assert len(calls) == 1, "no second decode may start beside the stuck one"


def test_a_decode_that_never_finishes_restarts_the_server(monkeypatch):
    release = threading.Event()
    exited = threading.Event()
    monkeypatch.setattr(m, "HUNG_EXIT_SECONDS", 0.1)
    monkeypatch.setattr(m, "_hard_exit", exited.set)
    monkeypatch.setattr(m, "_transcribe", lambda w, l, mo: release.wait(5) or "x")

    async def go():
        async with client() as c:
            await post(c)
            await asyncio.sleep(0.5)

    asyncio.run(go())
    release.set()
    assert exited.is_set()


def test_finished_decode_cancels_the_restart(monkeypatch):
    exited = threading.Event()
    monkeypatch.setattr(m, "INFERENCE_TIMEOUT", 0.05)
    monkeypatch.setattr(m, "HUNG_EXIT_SECONDS", 0.1)
    monkeypatch.setattr(m, "_hard_exit", exited.set)
    monkeypatch.setattr(m, "_transcribe", lambda w, l, mo: time.sleep(0.1) or "ok")

    async def go():
        async with client() as c:
            await post(c)
            await asyncio.sleep(0.4)

    asyncio.run(go())
    assert not exited.is_set()


def test_network_host_without_token_is_refused():
    with pytest.raises(SystemExit):
        m.require_token_for_host(token="", host="100.64.0.5")
    m.require_token_for_host(token="", host="127.0.0.1")
    m.require_token_for_host(token="t", host="100.64.0.5")


def test_audio_files_outlive_a_timed_out_decode_and_are_removed_after(monkeypatch):
    import os
    release = threading.Event()
    seen = {}

    def slow(wav, lang, mode):
        seen["wav"] = wav
        release.wait(5)
        seen["existed_at_end"] = os.path.exists(wav)
        return "late"

    monkeypatch.setattr(m, "_transcribe", slow)

    async def go():
        async with client() as c:
            r = await post(c)
            assert r.status_code == 504
            assert os.path.exists(seen["wav"]), "request ended but the decode still needs its audio"
            release.set()
            for _ in range(50):
                if not os.path.exists(seen["wav"]):
                    break
                await asyncio.sleep(0.02)

    asyncio.run(go())
    assert seen["existed_at_end"] is True
    assert not os.path.exists(seen["wav"])

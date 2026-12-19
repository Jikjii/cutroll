import json
import logging
import sqlite3
import subprocess
from contextlib import closing
from datetime import datetime, timedelta
from unittest.mock import MagicMock, Mock

import httpx
import pytest
from fastapi import FastAPI
from fastapi.testclient import TestClient
from httpx import AsyncClient

from api.dna import analyzer, cache, router

ENDPOINT = "/v2/dna/analyze"
VIDEO = "https://www.tiktok.com/@creator/video/123"
CDN = "https://v16m.tiktokcdn-us.com"


@pytest.fixture
def client(tmp_path, monkeypatch, caplog):
    for variable in ("DATABASE_URL", "ENSEMBLEDATA_API_TOKEN", "APIFY_API_TOKEN"):
        monkeypatch.delenv(variable, raising=False)
    monkeypatch.setattr(cache, "SQLITE_PATH", tmp_path / "cache.sqlite3")
    monkeypatch.setattr("shutil.which", lambda tool: tool)
    caplog.set_level(logging.INFO, logger="uvicorn.error")

    def yt_dlp(args, cwd, **kwargs):
        assert "yt_dlp" in args
        (cwd / "001.mp4").write_bytes(b"video")
        process = MagicMock()
        process.__enter__.return_value.wait.return_value = 0
        return process

    def ffmpeg(args, **kwargs):
        if args[0] == "ffprobe":
            return subprocess.CompletedProcess(args, 0, b'{"streams":[{"duration":"9"}]}')
        assert args[0] == "ffmpeg"
        return subprocess.CompletedProcess(args, 0, b"strip", b"")

    gemini = MagicMock()
    gemini.return_value.__enter__.return_value.models.generate_content.return_value.text = json.dumps({
        "zoom_frequency": 0.5, "zoom_scale": 1.12, "meme_density": 0.2,
        "broll_confidence_threshold": 0.75, "style_summary": "Slow pans.",
    })
    monkeypatch.setattr(analyzer.genai, "Client", gemini)
    monkeypatch.setattr(subprocess, "Popen", Mock(side_effect=yt_dlp))
    monkeypatch.setattr(subprocess, "run", Mock(side_effect=ffmpeg))
    monkeypatch.setattr(httpx, "AsyncClient", Mock(side_effect=AssertionError("Unexpected HTTP")))
    app = FastAPI()
    app.include_router(router.router)
    with TestClient(app) as session:
        yield session


@pytest.mark.parametrize("first,second,key", [
    (" @CrEaTor ", "https://m.tiktok.com/@CREATOR/?lang=en", "creator"),
    ("https://tiktok.com/@CREATOR/video/123/?share=1", VIDEO + "#abc", VIDEO),
    ("https://vm.tiktok.com/aBc/?ref=1", "https://vm.tiktok.com/aBc", "https://vm.tiktok.com/aBc/"),
])
def test_persistent_hit_skips_entire_pipeline(client, monkeypatch, caplog, first, second, key):
    fresh = client.post(ENDPOINT, json={"tiktok_input": first}).json()
    assert fresh["cache_hit"] is False
    assert "path=yt_dlp" in caplog.text
    with closing(sqlite3.connect(cache.SQLITE_PATH)) as db:
        row = db.execute("SELECT cache_key, created_at, expires_at FROM creator_dna_cache").fetchone()
        assert row[0] == key
        assert datetime.fromisoformat(row[2]) - datetime.fromisoformat(row[1]) == timedelta(days=14)
    for call in (subprocess.Popen, subprocess.run, analyzer.genai.Client):
        assert call.called
        call.reset_mock()
    monkeypatch.setattr("shutil.which", lambda tool: None)
    monkeypatch.setenv("APIFY_API_TOKEN", "unused")
    hit = client.post(ENDPOINT, data={"tiktok_input": second})
    assert hit.json() == {**fresh, "cache_hit": True}
    assert "path=cache_hit" in caplog.text
    for call in (subprocess.Popen, subprocess.run, analyzer.genai.Client, httpx.AsyncClient):
        call.assert_not_called()


@pytest.mark.parametrize("refresh", ["expire", "json", "form"])
def test_bypass_replaces_entry(client, monkeypatch, refresh):
    now = datetime(2026, 1, 1)
    monkeypatch.setattr(cache, "_now", lambda: now)
    body = {"tiktok_input": "@creator"}
    first = client.post(ENDPOINT, json=body).json()
    if refresh == "expire":
        now += timedelta(days=14)
        updated = client.post(ENDPOINT, json=body)
    elif refresh == "form":
        updated = client.post(ENDPOINT, data={**body, "force_refresh": "true"})
    else:
        updated = client.post(ENDPOINT, json={**body, "force_refresh": True})
    assert updated.json()["cache_hit"] is False
    assert first["dna"]["id"] != updated.json()["dna"]["id"]
    assert client.post(ENDPOINT, json=body).json() == {**updated.json(), "cache_hit": True}
    assert analyzer.genai.Client.call_count == subprocess.Popen.call_count == 2


def test_upload_never_touches_cache(client, caplog):
    response = client.post(ENDPOINT, files={"files": ("saved.mp4", b"video")})
    assert response.json()["cache_hit"] is False
    assert "path=upload" in caplog.text
    assert not cache.SQLITE_PATH.exists()
    subprocess.Popen.assert_not_called()


def mock_scraper(monkeypatch, handler):
    # Use the real client and stream/context managers with an in-process transport.
    monkeypatch.setattr(httpx, "AsyncClient", lambda **kwargs: AsyncClient(
        transport=httpx.MockTransport(handler), **kwargs))


@pytest.mark.parametrize("provider", ["ensembledata", "apify"])
@pytest.mark.parametrize("source", ["@creator", VIDEO])
def test_provider_primary(client, monkeypatch, caplog, provider, source):
    monkeypatch.setenv(provider.upper() + "_API_TOKEN", "test-token")
    downloaded = []

    def respond(request):
        assert request.extensions["timeout"]["read"] <= 28
        if request.url.host == "v16m.tiktokcdn-us.com":
            assert "authorization" not in request.headers
            downloaded.append(request.url.path)
            return httpx.Response(200, content=b"video")
        durations = [60, 61, 1, 2, 3, 4] if source.startswith("@") else [1]
        if provider == "ensembledata":
            assert request.url.params["token"] == "test-token"
            if source.startswith("@"):
                assert request.url.path == "/apis/tt/user/posts"
                assert request.url.params["username"] == "creator"
            else:
                assert request.url.path == "/apis/tt/post/info"
                assert request.url.params["url"] == VIDEO
            posts = [{"video": {"duration": n * 1000, "play_addr": {"url_list": [f"{CDN}/{n}"]}}}
                     for n in durations]
            return httpx.Response(200, json={"data": {"data": posts} if source.startswith("@") else posts})
        assert request.url.host == "api.apify.com"
        assert request.headers["authorization"] == "Bearer test-token"
        body = json.loads(request.content)
        assert body["downloadWithoutWatermark"] and body["shouldDownloadVideos"]
        if source.startswith("@"):
            assert body["profiles"] == ["creator"]
        else:
            assert body["postURLs"] == [VIDEO]
        return httpx.Response(200, json=[{"duration": n, "downloadUrl": f"{CDN}/{n}"} for n in durations])

    mock_scraper(monkeypatch, respond)
    response = client.post(ENDPOINT, json={"tiktok_input": source})
    assert response.status_code == 200
    assert downloaded == (["/1", "/2", "/3"] if source.startswith("@") else ["/1"])
    assert response.json()["breakdown"]["videos_analyzed"] == len(downloaded)
    assert f"path={provider}" in caplog.text
    subprocess.Popen.assert_not_called()


@pytest.mark.parametrize("failure", ["unset", "rate_limit", "timeout", "bad_url", "blocked_download"])
def test_yt_dlp_fallback(client, monkeypatch, failure):
    def respond(request):
        if failure == "rate_limit":
            return httpx.Response(429)
        if failure == "timeout":
            raise httpx.ReadTimeout("timeout")
        if request.url.host == "api.apify.com":
            url = "https://127.0.0.1/private" if failure == "bad_url" else CDN + "/1"
            return httpx.Response(200, json=[{"duration": 10, "downloadUrl": url}])
        assert request.url.host == "v16m.tiktokcdn-us.com"
        return httpx.Response(403)

    if failure != "unset":
        monkeypatch.setenv("APIFY_API_TOKEN", "test")
        mock_scraper(monkeypatch, respond)
    response = client.post(ENDPOINT, json={"tiktok_input": VIDEO})
    assert response.status_code == 200
    subprocess.Popen.assert_called_once()
    assert subprocess.Popen.call_args.args[0][-1] == VIDEO


def test_second_provider_keeps_playable_clip(client, monkeypatch, caplog):
    monkeypatch.setenv("ENSEMBLEDATA_API_TOKEN", "test")
    monkeypatch.setenv("APIFY_API_TOKEN", "test")
    hosts = []

    def respond(request):
        hosts.append(request.url.host)
        if request.url.host == "ensembledata.com":
            return httpx.Response(429)
        if request.url.host == "api.apify.com":
            return httpx.Response(200, json=[
                {"duration": 13, "downloadUrl": CDN + "/blocked"},
                {"duration": 14, "downloadUrl": CDN + "/good"},
            ])
        if request.url.path == "/blocked":
            return httpx.Response(403)
        return httpx.Response(200, content=b"video")

    mock_scraper(monkeypatch, respond)
    response = client.post(ENDPOINT, json={"tiktok_input": "@creator"})
    assert hosts[:2] == ["ensembledata.com", "api.apify.com"]
    assert response.json()["breakdown"]["videos_analyzed"] == 1
    assert "path=apify" in caplog.text
    subprocess.Popen.assert_not_called()


def test_all_blocked(client, monkeypatch):
    monkeypatch.setenv("ENSEMBLEDATA_API_TOKEN", "test")
    mock_scraper(monkeypatch, lambda request: httpx.Response(429))
    subprocess.Popen.side_effect = FileNotFoundError()
    response = client.post(ENDPOINT, json={"tiktok_input": "@creator"})
    assert response.status_code == 422
    assert ".mp4" in response.json()["detail"] and "Photos" in response.json()["detail"]
    assert cache.get("creator") is None
    analyzer.genai.Client.assert_not_called()

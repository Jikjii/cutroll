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

from api.dna import analyzer, cache, ingest, router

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
        if "yt_dlp" in args:
            assert "--skip-download" in args and "--flat-playlist" in args
            return subprocess.CompletedProcess(args, 0, b"")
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
    assert response.json()["dna"]["avatar_url"] is None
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
            if request.url.path.endswith("user/posts"):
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
        if not body["shouldDownloadVideos"]:
            assert body["resultsPerPage"] == 15 and body["profiles"] == ["creator"]
            return httpx.Response(200, json=[])
        assert body["downloadWithoutWatermark"] and body["resultsPerPage"] == 3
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

@pytest.mark.parametrize("provider", ["ensembledata", "apify"])
def test_profile_scan_clusters_and_round_trips(client, monkeypatch, provider):
    monkeypatch.setenv(provider.upper() + "_API_TOKEN", "test-token")
    avatar = CDN + "/avatar.jpg"
    downloads = []
    scans = []

    def respond(request):
        if request.url.host == "v16m.tiktokcdn-us.com":
            downloads.append(request.url.path)
            return httpx.Response(200, content=b"video")
        if provider == "ensembledata":
            scans.append(request.url.path)
            return httpx.Response(200, json={"data": [{
                "author": {"avatar_medium": {"url_list": [avatar]}},
                "statistics": {"play_count": n}, "desc": f"series {n % 5}",
                "video": {"duration": 9000, "play_addr": {"url_list": [f"{CDN}/{n}"]},
                          "cover": {"url_list": [f"{CDN}/{n}.jpg"]}},
            } for n in range(20)]})
        body = json.loads(request.content)
        if body["shouldDownloadVideos"]:
            assert body["resultsPerPage"] == 3
            return httpx.Response(200, json=[{"duration": 9, "downloadUrl": f"{CDN}/{n}"} for n in range(3)])
        scans.append(body)
        assert body["resultsPerPage"] == 15
        return httpx.Response(200, json=[{
            "authorMeta": {"avatar": avatar}, "text": f"series {n % 5}", "playCount": n,
            "videoMeta": {"coverUrl": f"{CDN}/{n}.jpg"},
        } for n in range(15)])

    mock_scraper(monkeypatch, respond)
    generate = analyzer.genai.Client.return_value.__enter__.return_value.models.generate_content
    style = json.loads(generate.return_value.text)
    style.update(formats=[
        {"title": f"Series {i}", "vibe_tag": "Cozy mornings", "video_indices": [i + 5, i],
         "target_cut_cadence_sec": 1.8} for i in range(5)
    ], signature_intro={"type": "rapid_montage", "title_text": "Morning", "clip_count": 10,
                        "clip_duration_ms": 500})
    generate.return_value.text = json.dumps(style)
    body = {"tiktok_input": "@creator"}
    result = client.post(ENDPOINT, json=body).json()
    assert len(scans) == 1 and downloads == ["/0", "/1", "/2"]
    evidence = json.loads(generate.call_args.kwargs["contents"][0])
    assert evidence["videos_analyzed"] == 3 and len(evidence["recent_videos"]) == 15
    assert evidence["recent_videos"][-1] == {"index": 14, "caption": "series 4", "views": 14}
    dna = result["dna"]
    assert dna["avatar_url"] == avatar
    assert len(dna["formats"]) == 4 and dna["selected_format_id"] == dna["formats"][0]["id"]
    assert dna["formats"][0]["thumbnail_url"] == CDN + "/5.jpg"
    assert dna["formats"][0]["target_cut_cadence_sec"] == 1.8
    assert dna["signature_intro"]["enabled"] and dna["signature_intro"]["clip_count"] == 10
    assert client.post(ENDPOINT, json=body).json() == {**result, "cache_hit": True}
    generate.assert_called_once()


def test_yt_profile_metadata_only(tmp_path, monkeypatch):
    (tmp_path / "001.info.json").write_text(json.dumps({
        "uploader": "creator", "uploader_avatar": CDN + "/pfp",
    }))

    def listing(args, **kwargs):
        assert "--skip-download" in args and "--flat-playlist" in args
        assert args[args.index("--playlist-end") + 1] == "15"
        assert args[-1] == "https://www.tiktok.com/@creator"
        return subprocess.CompletedProcess(args, 0, b'{"title":"Study vlog","view_count":99}')

    monkeypatch.setattr(subprocess, "run", listing)
    profile = ingest._yt_profile(tmp_path, ingest.tiktok_source("https://vm.tiktok.com/abc/"))
    assert profile.avatar_url == CDN + "/pfp" and profile.name == "@creator"
    assert profile.videos == [{"caption": "Study vlog", "views": 99, "thumbnail_url": None}]


def test_signature_schema_and_selection():
    from api.director.models import CreatorDNA, SignatureIntro
    from pydantic import ValidationError

    assert not SignatureIntro().enabled
    assert SignatureIntro(type="cold_open").enabled
    assert not SignatureIntro(type="rapid_montage", enabled=False).enabled
    for bad in ({"type": "unknown"}, {"clip_count": 11}, {"clip_duration_ms": 0}):
        with pytest.raises(ValidationError):
            SignatureIntro(**bad)
    formats = [{"id": key, "title": key, "vibe_tag": "Slow cuts"} for key in ("a", "b")]
    assert CreatorDNA(formats=formats, selected_format_id="b").selected_format_id == "b"
    assert CreatorDNA(formats=formats, selected_format_id="stale").selected_format_id == "a"
    assert not analyzer._formats([analyzer.FormatCluster(title="Only once", vibe_tag="Soft light",
                                                         video_indices=[0, 0, 15])], [{}])

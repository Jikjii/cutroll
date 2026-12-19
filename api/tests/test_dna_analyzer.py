import json
import subprocess
from pathlib import Path
from unittest.mock import MagicMock

import pytest
from fastapi.testclient import TestClient

from api.director.models import CreatorDNA
from api.dna import analyzer, cache, ingest, media

ENDPOINT = "/v2/dna/analyze"
LOG = """
[Parsed_showinfo_2 @ 123] n: 0 pts: 10 pts_time:1.23456 duration: 1
[Parsed_showinfo_2 @ 123] n: 1 pts: 11 pts_time:5
[Parsed_showinfo_2 @ 123] n: 2 pts: 12 pts_time:8
[silencedetect @ 123] silence_start: 7.76
[silencedetect @ 123] silence_end: 8.04 | silence_duration: 0.28
"""
STYLE = dict(zoom_frequency=0.6, zoom_scale=1.13, meme_density=0.4,
             broll_confidence_threshold=0.8, style_summary="Fast hooks and frequent punch-ins.")


def test_parse_cut_timestamps():
    extra = "\nnoise pts_time:2\nshowinfo pts_time:0\nshowinfo pts_time:5\nshowinfo pts_time:10"
    assert media.parse_cuts(LOG + extra, 10000) == [1235, 5000, 8000]


@pytest.mark.parametrize("pause,expected", [(45, 80), (220, 220), (800, 350)])
def test_silence_before_cut(pause, expected):
    log = f"silence_start: 0.2 silence_end: 1.4\nsilence_start: {2 - pause / 1000} silence_end: 2.5"
    pauses = media.pauses_before_cuts(log, [2000])
    assert pauses == [pause]
    assert analyzer.pacing([media.Clip(3000, [2000], pauses, b"")]).max_pause_ms == expected


def test_pooled_pacing_and_short_clip_fallback():
    short = media.Clip(3000, [1000, 2000], [], b"")
    metrics = analyzer.pacing([short])
    assert metrics.target_cut_cadence_sec == metrics.hook_cut_cadence_sec == 1
    assert metrics.max_pause_ms == 150
    combined = analyzer.pacing([short, media.Clip(11000, [5000, 8000], [], b"")])
    assert combined.hook_cut_cadence_sec == 2
    assert combined.target_cut_cadence_sec == 3
    assert combined.avg_cut_cadence_sec == 2.333


@pytest.fixture
def client(monkeypatch, tmp_path):
    for variable in ("DATABASE_URL", "ENSEMBLEDATA_API_TOKEN", "APIFY_API_TOKEN"):
        monkeypatch.delenv(variable, raising=False)
    monkeypatch.setattr(cache, "SQLITE_PATH", tmp_path / "cache.sqlite3")
    monkeypatch.setenv("GEMINI_API_KEY", "test")
    monkeypatch.setenv("CUTROLL_DB_PATH", str(tmp_path / "dna.db"))
    from api.main import app

    def ffmpeg(args, **kwargs):
        if "yt_dlp" in args:
            assert "--skip-download" in args and "--flat-playlist" in args
            return subprocess.CompletedProcess(args, 0, b"")
        assert kwargs["timeout"] <= 25
        if args[0] == "ffprobe":
            assert Path(args[-1]).read_bytes() == b"video"
            return subprocess.CompletedProcess(args, 0, b'{"streams":[{"duration":"11"}]}')
        assert "-t" in args and "60" in args
        if "image2pipe" in args:
            assert "tile=" in args[args.index("-vf") + 1]
            return subprocess.CompletedProcess(args, 0, b"strip")
        assert "gt(scene,0.28)" in args[args.index("-vf") + 1]
        assert "silencedetect" in args[args.index("-af") + 1]
        return subprocess.CompletedProcess(args, 0, stderr=LOG.encode())

    gemini = MagicMock()
    generate = gemini.return_value.__enter__.return_value.models.generate_content
    generate.return_value.text = json.dumps(STYLE)
    monkeypatch.setattr(analyzer.genai, "Client", gemini)
    monkeypatch.setattr("shutil.which", lambda name: name)
    monkeypatch.setattr(subprocess, "run", ffmpeg)
    with TestClient(app) as session:
        yield session, generate


@pytest.mark.parametrize("value", ["@creator", "https://www.tiktok.com/@creator/video/123?lang=en"])
def test_tiktok_ingest(client, monkeypatch, value):
    session, generate = client
    process = MagicMock()
    process.__enter__.return_value.wait.return_value = 0
    folders = []

    def download(args, cwd, **kwargs):
        assert args[-1].startswith("https://www.tiktok.com/@creator") and "?" not in args[-1]
        assert args[args.index("--playlist-end") + 1] == "3"
        assert "*0-60" in args and "480" in args[args.index("--format") + 1]
        folders.append(cwd)
        (cwd / "001.mp4").write_bytes(b"video")
        return process

    monkeypatch.setattr(subprocess, "Popen", download)
    response = session.post(ENDPOINT, json={"tiktok_input": value})
    assert response.status_code == 200, response.text
    assert response.json()["dna"]["name"] == "@creator"
    process.__enter__.return_value.wait.assert_called_once_with(timeout=30)
    assert not folders[0].exists()
    generate.assert_called_once()


def test_blocked_handle(client, monkeypatch):
    session, generate = client
    popen = MagicMock()
    popen.return_value.__enter__.return_value.wait.return_value = 1
    monkeypatch.setattr(subprocess, "Popen", popen)
    response = session.post(ENDPOINT, data={"tiktok_input": "@blocked"})
    assert response.status_code == 422
    assert "Photos" in response.json()["detail"] and ".mp4" in response.json()["detail"]
    generate.assert_not_called()


def test_download_timeout(client, monkeypatch):
    session, generate = client
    popen = MagicMock()
    process = popen.return_value.__enter__.return_value
    process.wait.side_effect = subprocess.TimeoutExpired("yt-dlp", 30)
    monkeypatch.setattr(subprocess, "Popen", popen)
    kill_group = MagicMock()
    monkeypatch.setattr(ingest.os, "killpg", kill_group, raising=False)
    response = session.post(ENDPOINT, json={"tiktok_input": "https://vm.tiktok.com/abc/"})
    assert response.status_code == 422 and "Photos" in response.json()["detail"]
    assert process.kill.called or kill_group.called
    generate.assert_not_called()


def test_upload_and_validated_dna(client):
    session, generate = client
    response = session.post(ENDPOINT, files=[("files", ("video.mp4", b"video", "video/mp4")),
                                             ("files", ("test.MOV", b"video", "video/quicktime"))])
    assert response.status_code == 200, response.text
    result = response.json()
    dna = CreatorDNA.model_validate(result["dna"])
    assert dna.id.startswith("clone-") and dna.display_name == dna.name
    assert dna.hook_cut_cadence_sec == 2.5 and dna.target_cut_cadence_sec == 3
    assert dna.max_pause_ms == 240 and dna.zoom_frequency == 0.6 and dna.meme_density == 0.4
    assert dna.seamless_loop and not dna.allow_ai_video and not dna.allow_text_cards
    assert result["breakdown"] == dict(videos_analyzed=2, total_cuts=6, cuts_per_minute=16.36,
                                       hook_cut_cadence_sec=2.5, target_cut_cadence_sec=3,
                                       avg_cut_cadence_sec=2.75, max_pause_ms=240,
                                       style_summary=STYLE["style_summary"])
    call = generate.call_args.kwargs
    assert call["model"] == "gemini-3.5-flash-lite"
    metrics, *strips = call["contents"]
    assert json.loads(metrics)["total_cuts"] == 6
    assert [part.inline_data.data for part in strips] == [b"strip", b"strip"]


def test_invalid_gemini_preserves_pacing(client):
    session, generate = client
    generate.return_value.text = json.dumps({**STYLE, "zoom_scale": 20})
    response = session.post(ENDPOINT, files={"files": ("a.mp4", b"video")})
    assert response.json()["dna"]["max_pause_ms"] == 240
    assert "defaults" in response.json()["breakdown"]["style_summary"]


def test_reject_invalid_inputs_and_missing_tools(client, monkeypatch):
    session, generate = client
    upload = [("files", ("v.mp4", b"video"))]
    assert session.post(ENDPOINT).status_code == 422
    assert session.post(ENDPOINT, files=upload * 4).status_code == 422
    assert session.post(ENDPOINT, files=upload, data={"tiktok_input": "@name"}).status_code == 422
    assert session.post(ENDPOINT, files={"files": ("a.jpg", b"photo")}).status_code == 422
    assert session.post(ENDPOINT, json={"tiktok_input": "https://www.tiktok.com.fake/@a"}).status_code == 422
    monkeypatch.setattr("shutil.which", lambda name: None)
    assert session.post(ENDPOINT, files=upload).status_code == 503
    generate.assert_not_called()

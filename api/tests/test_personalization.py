import json
import sqlite3
from pathlib import Path

import pytest
from fastapi import FastAPI
from fastapi.testclient import TestClient

from api.dna import analyzer
from api.dna.store import get_dna, upsert_dna
from api.personalization_router import router
from api.schemas import CreatorDNA, GeminiDNADraft, HumorStyle, ZeitgeistKind
from api.templates.registry import get_template, list_templates
from api.zeitgeist.index import initialize, search_zeitgeist


REQUEST = dict(profile_id="creator", display_name="Mira", reference_frames_jpeg_base64=[],
               reference_transcripts=["An awkward, deadpan joke."])
FIXTURE = Path(__file__).resolve().parents[2] / "contracts" / "v2_creator_dna.fixture.json"


@pytest.fixture(autouse=True)
def database(tmp_path, monkeypatch):
    path = tmp_path / "data" / "test.db"
    monkeypatch.setenv("CUTROLL_DB_PATH", str(path))
    monkeypatch.delenv("GEMINI_API_KEY", raising=False)
    monkeypatch.delenv("GEMINI_MODEL", raising=False)
    return path


@pytest.fixture
def client():
    app = FastAPI()
    app.include_router(router)
    with TestClient(app) as session:
        yield session


def test_startup_and_presets(client, database):
    assert database.exists()
    assert client.get("/v2/profile/creator").status_code == 404
    presets = client.get("/v2/profile/presets").json()
    assert {p["profile_id"] for p in presets} == {
        "tiktok_shop_ugc", "commentary_rant", "founder_vlog", "deadpan_storytime", "luxury_minimal", "chaotic_commentary"
    }
    assert all(CreatorDNA.model_validate(p) for p in presets)
    assert len({p["avg_shot_ms"] for p in presets}) == 6


def test_fixture_round_trip():
    dna = CreatorDNA.model_validate_json(FIXTURE.read_text())
    assert upsert_dna(dna) == get_dna(dna.profile_id) == dna
    assert dna.version == 4


def test_local_analysis(client):
    def analyze(**kwargs):
        return client.post("/v2/profile/analyze", json={**REQUEST, **kwargs}).json()["dna"]

    first = analyze()
    assert first["humor_style"] == "dry_deadpan"
    assert client.get("/v2/profile/creator").json() == first
    assert analyze() == {**first, "version": 2}
    slow = analyze(style_notes="Slow luxury. No memes, no overlays.")
    assert slow["caption_style"] == "editorial_serif"
    assert slow["avg_shot_ms"] > first["avg_shot_ms"]
    assert slow["meme_density"] == slow["overlay_frequency"] == 0


@pytest.mark.parametrize("shot,expected", [(-50, 800), (7600, 5000), (1450, 1450)])
def test_multimodal_analysis(client, monkeypatch, shot, expected):
    monkeypatch.setenv("GEMINI_API_KEY", "fake")
    draft = json.loads(FIXTURE.read_text())
    if shot == 1450:
        monkeypatch.setenv("GEMINI_MODEL", "custom-model")
    else:
        draft.update(avg_shot_ms=shot, meme_density=2, overlay_frequency=-1)

    class FakeClient:
        def __init__(self, api_key):
            assert api_key == "fake"
            self.models = self

        def __enter__(self):
            return self

        def __exit__(self, *args):
            pass

        def generate_content(self, model, contents, config):
            assert model == ("custom-model" if shot == 1450 else "gemini-3.5-flash-lite")
            assert config.response_schema is GeminiDNADraft
            assert "Light" in contents[0] and "awkward" in contents[0]
            assert contents[1].inline_data.mime_type == "image/jpeg"
            assert contents[1].inline_data.data == b"abc"
            self.parsed = GeminiDNADraft.model_validate(draft) if shot == 1450 else None
            self.text = json.dumps(draft)
            return self

    monkeypatch.setattr(analyzer.genai, "Client", FakeClient)
    payload = {**REQUEST, "reference_frames_jpeg_base64": ["YWJj"], "style_notes": "Light"}
    dna = client.post("/v2/profile/analyze", json=payload).json()["dna"]
    assert dna == client.get("/v2/profile/creator").json()
    assert dna["version"] == 1 and dna["display_name"] == "Mira"
    assert dna["avg_shot_ms"] == expected
    assert dna["avoid_tags"] == draft["avoid_tags"]
    assert (dna["meme_density"], dna["overlay_frequency"]) == (
        (0.25, 0.5) if shot == 1450 else (1, 0)
    )


def edit(client, event, **fields):
    response = client.post("/v2/profile/feedback", json={
        "profile_id": "creator", "event_type": event, **fields
    })
    assert response.status_code == 200 and response.json()["applied_delta_summary"]
    return response.json()["dna"]


def test_feedback_history_and_source_preferences(client, database):
    first = edit(client, "swapped_beat", source="talking_head")
    assert first["version"] == 2 and first["preferred_sources"][0] == "talking_head"
    second = edit(client, "swapped_beat", source="talking_head")
    assert second["preferred_sources"][1] == "talking_head"
    assert "talking_head" in second["pacing_notes"]
    assert edit(client, "exported", source="talking_head")["preferred_sources"][0] == "talking_head"
    assert edit(client, "swapped_beat", source="talking_head")["preferred_sources"][0] == "talking_head"
    assert edit(client, "changed_caption_style", caption_style="custom")["caption_style"] == "custom"
    dna = edit(client, "changed_template", template_id="myth_vs_reality")
    assert "myth_vs_reality" in dna["pacing_notes"]
    assert client.get("/v2/profile/creator").json() == dna
    db = sqlite3.connect(database)
    try:
        assert db.execute("SELECT version FROM profile_feedback ORDER BY id").fetchall() == [
            (v,) for v in range(2, 8)
        ]
    finally:
        db.close()


def test_feedback_convergence(client):
    client.post("/v2/profile/analyze", json=REQUEST)
    for i in range(1, 7):
        overlay = edit(client, "deleted_overlay", overlay_type="sticker")
        assert overlay["overlay_frequency"] == pytest.approx(max(0, .24 - .08 * i))
        dna = edit(client, "rejected_meme", meme_id="silent_stare")
        assert dna["meme_density"] == pytest.approx(max(0, .22 - .1 * i))
        assert dna["version"] == 1 + 2 * i
    assert dna["avoid_tags"].count("silent_stare") == dna["avoid_tags"].count("sticker") == 1
    assert "silent_stare" not in {x.item_id for x in search_zeitgeist("stare", avoid_tags=dna["avoid_tags"])}


def test_templates(client):
    all_templates = client.get("/v2/templates").json()["templates"]
    assert len({t["template_id"] for t in all_templates}) == 10
    for fmt, count in [("video", 6), ("carousel", 4)]:
        result = client.get("/v2/templates", params={"format": fmt}).json()["templates"]
        assert len(result) == count and all(t["format"] == fmt for t in result)
        for t in result:
            slots = t["slots"]
            assert [s["slot_index"] for s in slots] == list(range(len(slots)))
            assert all(0 < s["min_ms"] <= s["max_ms"] for s in slots)
            if fmt == "carousel":
                assert len(slots) == int(t["template_id"].split("_")[-1])
            else:
                assert t["target_aspect"] == "9:16"
    assert client.get("/v2/templates?format=other").status_code == 422
    assert get_template("missing") is None
    template = list_templates()[0]
    template.slots.clear()
    assert get_template(template.template_id).slots


def test_direct_seed_search():
    items = search_zeitgeist("", limit=100)
    assert len(items) == 30
    assert {i.kind for i in items} == set(ZeitgeistKind)
    assert {style for i in items for style in i.humor_styles} == set(HumorStyle)
    assert items[0].freshness_score == max(i.freshness_score for i in items)
    deadpan = [i for i in items if HumorStyle.dry_deadpan in i.humor_styles]
    assert search_zeitgeist("", HumorStyle.dry_deadpan, limit=len(deadpan)) == deadpan
    assert search_zeitgeist("startup revenue dashboard")[0].item_id == "zero_sales"


def test_search_filters_and_live_ingest(client):
    url = "/v2/zeitgeist/search"
    params = {"q": "awkward stare", "humor_style": "dry_deadpan", "limit": 1}
    result = client.get(url, params=params).json()
    assert len(result) == 1 and result[0]["item_id"] == "silent_stare"
    items = client.get(url, params={**params, "limit": 100,
                                   "avoid_tags": ["Awkward, GLITCH", "coffee"]}).json()
    assert items and len(items) < 30
    assert all(not {"awkward", "glitch", "coffee"}.intersection(i["tags"]) for i in items)
    assert client.get(url, params={"q": "", "limit": 0}).status_code == 422
    hosted = {**result[0], "asset_url": "https://media.example.com/stare.gif"}
    new = {**hosted, "item_id": "new", "tags": ["telescope", "astronomy"]}
    assert client.post("/v2/zeitgeist/ingest", json=[hosted, new]).json() == {"ingested": 2}
    initialize()
    assert client.get(url, params=params).json() == [hosted]
    assert client.get(url, params={"q": "telescope", "limit": 1}).json() == [new]
    assert len(search_zeitgeist("", limit=100)) == 31

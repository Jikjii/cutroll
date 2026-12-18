"""Exercise the production router graph with real templates, SQLite and seed data."""

import json
from unittest.mock import patch

import httpx
import pytest
from fastapi.testclient import TestClient

from api.tests.test_director_fulfillment import beat, gemini, reply
from api.tests.test_schemas import fixture


@pytest.fixture
def client(tmp_path, monkeypatch):
    monkeypatch.setenv("CUTROLL_DB_PATH", str(tmp_path / "integration.db"))
    monkeypatch.setenv("GEMINI_API_KEY", "test")
    for key in ("KLIPY_API_KEY", "GIPHY_API_KEY", "ALLOW_SERVER_GIPHY"):
        monkeypatch.delenv(key, raising=False)
    from api.main import app

    with TestClient(app) as session:
        yield session


def test_mounted_routes_and_upsert(client):
    paths = client.get("/openapi.json").json()["paths"]
    assert {"/edl", "/v1/edl", "/v2/direct", "/v2/profile/analyze", "/v2/profile/feedback",
            "/v2/profile/presets", "/v2/templates", "/v2/zeitgeist/search",
            "/v2/zeitgeist/ingest"} <= paths.keys()
    assert {"get", "put"} <= paths["/v2/profile/{profile_id}"].keys()
    dna = fixture("creator_dna")
    path = "/v2/profile/" + dna["profile_id"]
    assert client.put(path, json=dna).json() == dna
    assert client.put(path, json={**dna, "display_name": "New"}).json()["version"] == dna["version"] + 1
    assert client.get(path).json()["display_name"] == "New"
    assert client.put(path, json={**dna, "profile_id": "other"}).status_code == 400


def test_feedback_seeds_once_and_direct_uses_learned_profile_and_template(client):
    presets = client.get("/v2/profile/presets").json()
    preset = next(p for p in presets if p["profile_id"] == "deadpan_storytime")
    dna = {**preset, "profile_id": "new-install"}
    event = {"profile_id": dna["profile_id"], "event_type": "rejected_meme", "current_dna": dna}
    learned = client.post("/v2/profile/feedback", json=event).json()["dna"]
    assert learned == {**dna, "version": 2, "meme_density": 0.12}
    latest = client.post("/v2/profile/feedback", json=event).json()["dna"]
    assert latest == {**dna, "version": 3, "meme_density": 0.02}
    legacy = client.post("/v2/profile/feedback", json={
        "profile_id": preset["profile_id"], "event_type": "exported",
    }).json()["dna"]
    assert legacy == {**preset, "version": 2}

    templates = client.get("/v2/templates?format=video").json()["templates"]
    template = next(t for t in templates if t["template_id"] == "deadpan_storytime")
    model = gemini(reply([beat(source="meme_clip", fallback_query="silent_stare"),
                          beat(start_ms=1500, end_ms=2900, overlay_type="meme_popup",
                               overlay_text="Stare", meme_id="silent_stare")]))
    payload = {**fixture("direct_request"), "creator_dna": dna, "template_id": template["template_id"]}
    with patch.object(client.app.state, "director_client", model):
        response = client.post("/v2/direct", json=payload)
    assert response.status_code == 200, response.text
    prompt = json.loads(model.aio.models.generate_content.await_args.kwargs["contents"][0].text)
    assert prompt["template"] == template
    assert prompt["creator_dna"] == latest
    assert response.json()["applied_dna_version"] == latest["version"]
    assert "cutroll://seed/" not in response.text
    primary, decorated = response.json()["beats"]
    assert primary["source"] == "text_card" and primary["remote_asset_url"] is None
    # The planned decoration gets the single overlay slot ahead of a fallback.
    assert primary["overlay"] is None
    assert decorated["overlay"]["type"] == "callout_card"
    assert decorated["overlay"]["asset_url"] is None


@pytest.mark.parametrize("found", [True, False])
def test_direct_resolves_real_seed_or_falls_back(client, monkeypatch, found):
    monkeypatch.setenv("KLIPY_API_KEY", "test")
    seed = client.get("/v2/zeitgeist/search?q=silent_stare").json()[0]
    assert seed["asset_url"] == "cutroll://seed/silent_stare"
    url = "https://media.test/stare.mp4"
    requests = []

    def handle(request):
        requests.append(request)
        item = {"file": {"md": {"mp4": {"url": url}}}}
        return httpx.Response(200, json={"data": {"data": [item] if found else []}})

    model = gemini(reply([beat(source="meme_clip", fallback_query="silent_stare")]))
    media = httpx.AsyncClient(transport=httpx.MockTransport(handle))
    with patch.object(client.app.state, "director_client", model), patch.object(httpx, "AsyncClient", return_value=media):
        response = client.post("/v2/direct", json=fixture("direct_request"))
    assert response.status_code == 200, response.text
    assert "cutroll://seed/" not in response.text
    assert len(requests) == 1 and requests[0].url.host == "api.klipy.com"
    assert requests[0].url.params["q"] == " ".join([seed["title"], *seed["tags"][:3]])
    result = response.json()["beats"][0]
    assert result["remote_asset_url"] == (url if found else None)
    assert result["source"] == ("meme_clip" if found else "text_card")

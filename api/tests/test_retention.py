import json
from unittest.mock import patch

from fastapi.testclient import TestClient

from api.director import prosody, vision_director
from api.director.models import CreatorDNA, RetentionSignals, retention_presets
from api.fulfillment import fal_client, meme_client, pexels_client
from api.schemas import WordToken
from api.tests.test_director_fulfillment import OfflineTest, beat, gemini, reply


def words(count):
    return [WordToken(id=i, text=f"word{i}", startMs=i * 250, endMs=(i + 1) * 250) for i in range(count)]


def signals(energy):
    return RetentionSignals(
        energy_windows=energy, eye_anchor={"x": .45, "y": .35},
        visual_dead_zones=[{"start_ms": 0, "end_ms": len(energy) * 250}],
    )


def test_profiles_and_defaults():
    dna = CreatorDNA(id="custom", name="Custom")
    assert dna.max_pause_ms == 150 and dna.seamless_loop
    assert not dna.allow_ai_video and not dna.allow_text_cards
    shop, rant = retention_presets()
    assert shop.max_pause_ms == 140 and shop.preferred_sources[0] == "camera_roll"
    assert rant.hook_cut_cadence_sec == 1.5
    assert rant.zoom_frequency > shop.zoom_frequency and rant.meme_density > shop.meme_density


def test_requires_both_flat_signals_strictly_over_two_seconds():
    style = CreatorDNA()
    assert not prosody.detect(signals([.1] * 8), words(8), style).dead_zones
    assert not prosody.detect(signals([.1, .4] * 10), words(20), style).dead_zones
    audio = RetentionSignals(energy_windows=[.1] * 12)
    assert not prosody.detect(audio, words(12), style).dead_zones
    curve = signals([.1] * 10 + [.5] + [.02] * 9)
    cues = prosody.detect(curve, words(20), style)
    assert cues.dead_zones == [(0, 2500), (2750, 5000)]
    assert cues.peak_words == [2500]
    assert not prosody.detect(curve, words(8), style).peak_words


class RetentionDirectorTests(OfflineTest):
    async def test_untrusted_plan_and_failed_providers_return_to_speaker(self):
        self.req.mode = "talking_broll"
        self.req.words = words(12)
        self.req.allow_ai_generation = True
        self.req.max_ai_clips = 5
        sources = ["stock_video", "ai_video", "text_card", "unknown", "camera_roll", "meme_clip"]
        decisions = [
            beat(start_ms=i * 500, end_ms=i * 500 + 500, source=source,
                 visual_confidence=.5 if source == "camera_roll" else .98,
                 overlay_type="callout_card", overlay_position="center")
            for i, source in enumerate(sources)
        ]
        with (
            patch.object(fal_client, "generate_video") as fal,
            patch.object(pexels_client, "search_video") as stock,
            patch.object(meme_client, "search_reaction", return_value=None) as meme,
        ):
            result = await vision_director.direct(self.req, gemini(reply(decisions)))
        fal.assert_not_awaited()
        stock.assert_not_awaited()
        meme.assert_awaited_once()
        assert all(b.source == "talking_head" and not b.overlay for b in result.beats)
        assert result.fulfillment_summary.card_count == 0

    async def test_endpoint_marks_the_emphasis_word_and_trims_the_loop(self):
        from api.main import app

        self.req.mode = "talking_broll"
        self.req.words = words(18)
        self.req.retention_signals = signals([.1] * 12 + [.6] + [.12] * 5)
        model = gemini(reply([beat(source="talking_head", end_ms=5500, motion="none")]))
        with patch.object(app.state, "director_client", model), TestClient(app) as client:
            response = client.post("/v2/direct", json=self.req.model_dump(mode="json"))
        assert response.status_code == 200, response.text
        result = response.json()
        assert result["eye_anchor"] == {"x": .45, "y": .35}
        assert result["beats"][-1]["end_ms"] == result["clauses"][-1]["endMs"] == 4500
        assert result["loop_crossfade_ms"] == 40
        assert any(b["start_ms"] == 3000 and b["motion"] == "punch_in" for b in result["beats"])
        report = result["retention_report"]
        assert report["dead_zones_fixed"] == 1 and report["loop_tightness_ms"] == 0
        assert 0 <= report["predicted_hold_score"] <= 100
        prompt = json.loads(model.aio.models.generate_content.await_args.kwargs["contents"][0].text)
        assert prompt["dead_zones"] == [[0, 3000]] and prompt["peak_words"] == [3000]

    async def test_scoring_penalizes_slow_hook_and_uncovered_zones(self):
        self.req.mode = "talking_broll"
        model = gemini(reply([beat(source="talking_head", motion="none")]))
        result = await vision_director.direct(self.req, model)
        fast = result.retention_report
        self.req.words[0].startMs = 520
        self.req.creator_dna.seamless_loop = False
        slow = await vision_director.direct(self.req, model)
        assert slow.loop_crossfade_ms == 0
        assert slow.retention_report.warnings and slow.retention_report.hook_latency_ms == 520
        assert slow.retention_report.predicted_hold_score < fast.predicted_hold_score
        result.beats[0].source = "backdrop"
        report, _ = prosody.finish(result.beats, result.clauses, self.req.words,
                                   prosody.Cues([(0, 2500)], []), self.req.creator_dna)
        assert report.dead_zones_fixed == 0 and report.predicted_hold_score < slow.retention_report.predicted_hold_score

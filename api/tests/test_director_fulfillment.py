"""Offline contract, projection, concurrency and HTTP provider tests."""

import asyncio
import base64
import json
import os
import unittest
from types import SimpleNamespace
from unittest.mock import AsyncMock, Mock, patch

import httpx
from fastapi.testclient import TestClient

from api.director import vision_director
from api.fulfillment import fal_client, meme_client, pexels_client, waterfall
from api.schemas import (
    CarouselSlide, CreatorDNA, DirectRequest, DirectResponse, GeminiDirectorPlan, OutputFormat, TemplateBlueprint, WordToken,
)
from api.tests.test_schemas import fixture


def beat(**changes):
    return {
        **fixture("direct_response")["beats"][0],
        "candidate_index": 0, "visual_confidence": 0.95, "cleaned_text": None,
        "overlay_type": "none", **changes,
    }


def reply(beats=(), slides=(), **fields):
    return SimpleNamespace(
        text=json.dumps({"beats": beats, "carousel_slides": slides, **fields}),
        usage_metadata=SimpleNamespace(
            prompt_token_count=1000, candidates_token_count=900, thoughts_token_count=100,
        ),
    )


def gemini(response):
    return SimpleNamespace(aio=SimpleNamespace(models=SimpleNamespace(
        generate_content=AsyncMock(return_value=response),
    )))


class OfflineTest(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.enterContext(patch.dict(os.environ, {
            "GEMINI_API_KEY": "test-only", "GEMINI_DIRECTOR_MODEL": "", "GEMINI_MODEL": "",
            "FAL_KEY": "", "FAL_VIDEO_MODEL": "", "PEXELS_API_KEY": "",
            "KLIPY_API_KEY": "", "GIPHY_API_KEY": "", "ALLOW_SERVER_GIPHY": "",
        }))
        self.enterContext(patch.object(vision_director, "get_template", None))
        self.enterContext(patch.object(vision_director, "get_dna", None))
        self.enterContext(patch.object(meme_client, "search_zeitgeist", None))
        self.req = DirectRequest.model_validate(fixture("direct_request"))


class DirectorTests(OfflineTest):
    async def test_repairs_drift_and_drops_blank_beats_without_retry(self):
        model = gemini(reply([
            {}, None, "  ", beat(cleaned_text=" \t"), beat(visual_prompt=" "),
            beat(start_ms="1400", end_ms=-10, source=" Camera_Roll ", clip_start_ms=-5,
                 visual_confidence="1.2", confidence=-0.3, layout=" FULLSCREEN ",
                 motion=" Punch_In ", sfx=" POP ", overlay_type=" CALLOUT_CARD ",
                 overlay_start_ms=-20, overlay_duration_ms=0, overlay_position=" Top "),
            beat(start_ms=1500, end_ms=1500, source="invented", confidence=1.2),
        ]))
        result = await vision_director.direct(self.req, model)
        model.aio.models.generate_content.assert_awaited_once()
        first, second = result.beats
        self.assertEqual((first.start_ms, first.end_ms, first.clip_start_ms), (0, 1400, 0))
        self.assertEqual((first.source, first.confidence), ("camera_roll", 0))
        self.assertEqual((first.layout, first.motion, first.sfx), ("fullscreen", "punch_in", "pop"))
        self.assertEqual((first.overlay.type, first.overlay.position), ("callout_card", "top"))
        self.assertEqual((first.overlay.start_offset_ms, first.overlay.duration_ms), (0, 1))
        self.assertEqual((second.start_ms, second.end_ms), (1500, 2900))
        self.assertEqual((second.source, second.confidence), ("backdrop", 1))

    def test_normalizes_sources_without_selecting_unrelated_footage(self):
        slide = fixture("direct_response")["carousel_slides"][0]
        response = reply([
            beat(candidate_index=-1, fallback_source=" Text_Card ", visual_confidence=-1),
        ], [{**slide, "source": "unknown", "index": -1}])
        plan = vision_director._parse_plan(response.text, self.req.words)
        self.assertIsNone(plan.beats[0].candidate_index)
        self.assertEqual(plan.beats[0].visual_confidence, 0)
        self.assertEqual(plan.beats[0].fallback_source, "text_card")
        self.assertEqual((plan.carousel_slides[0].source, plan.carousel_slides[0].index), ("talking_head", 0))

    async def test_validation_retry_includes_compact_errors_and_counts_both_attempts(self):
        model = gemini(reply())
        generate = model.aio.models.generate_content
        generate.side_effect = [reply([beat(layout="PRIVATE-INPUT")]), reply([beat(confidence=2)])]
        with self.assertLogs(vision_director.__name__, level="WARNING") as logs:
            result = await vision_director.direct(self.req, model)
        first, retry = (call.kwargs for call in generate.await_args_list)
        self.assertEqual(first["config"].temperature, 0.25)
        self.assertEqual(retry["config"].temperature, 0.0)
        self.assertEqual(first["contents"], retry["contents"])
        self.assertIs(retry["config"].response_schema, GeminiDirectorPlan)
        errors = logs.records[0].args[-1]
        self.assertEqual(set(errors[0]), {"loc", "type", "msg"})
        self.assertEqual(errors[0]["loc"], ("beats", 0, "layout"))
        self.assertEqual(errors[0]["type"], "enum")
        hint = retry["config"].system_instruction.removeprefix(vision_director.SYSTEM_PROMPT)
        self.assertIn("layout", hint)
        self.assertIn(errors[0]["msg"], hint)
        self.assertNotIn("private-input", (hint + logs.output[0]).lower())
        self.assertEqual(result.beats[0].confidence, 1)
        self.assertAlmostEqual(result.fulfillment_summary.estimated_cost_usd, 0.0056)

    async def test_retries_invalid_json_once(self):
        model = gemini(reply())
        generate = model.aio.models.generate_content
        generate.side_effect = [SimpleNamespace(text="{"), reply([beat()])]
        result = await vision_director.direct(self.req, model)
        self.assertEqual(len(result.beats), 1)
        self.assertEqual(generate.await_count, 2)
        config = generate.await_args.kwargs["config"]
        self.assertEqual(config.temperature, 0.0)
        self.assertIn("line 1", config.system_instruction)

    def test_persistent_validation_failure_returns_502_after_two_attempts(self):
        from api.main import app

        model = gemini(reply([beat(start_ms="bad timestamp")]))
        with patch.object(app.state, "director_client", model), TestClient(app) as client:
            with self.assertLogs(vision_director.__name__, level="WARNING") as logs:
                response = client.post("/v2/direct", json=fixture("direct_request"))
        self.assertEqual(response.status_code, 502)
        self.assertEqual(model.aio.models.generate_content.await_count, 2)
        self.assertEqual(len(logs.records), 2)
        self.assertTrue(all("start_ms" in line for line in logs.output))
        self.assertNotIn("bad timestamp", response.text)

    async def test_transport_failure_is_not_retried(self):
        model = gemini(reply())
        model.aio.models.generate_content.side_effect = TimeoutError
        with self.assertRaisesRegex(vision_director.DirectorError, "timed out"):
            await vision_director.direct(self.req, model)
        model.aio.models.generate_content.assert_awaited_once()

    def test_invalid_projected_output_is_logged_as_upstream_failure(self):
        from api.main import app

        model = gemini(reply([beat()]))
        with (
            patch.object(app.state, "director_client", model),
            patch.object(vision_director, "fulfill", return_value="private invalid summary"),
            self.assertLogs("api.director_router", level="WARNING") as logs,
            TestClient(app) as client,
        ):
            response = client.post("/v2/direct", json=fixture("direct_request"))
        self.assertEqual(response.status_code, 502)
        self.assertIn("fulfillment_summary", logs.output[0])
        self.assertNotIn("private invalid summary", logs.output[0] + response.text)
        model.aio.models.generate_content.assert_awaited_once()

    def test_endpoint_multimodal_and_clamps(self):
        from api.main import app

        payload = fixture("direct_request")
        payload["candidates"] *= 21
        model = gemini(reply([
            beat(clause_id=11, start_ms=1300, end_ms=9999, candidate_index=20),
            beat(clip_start_ms=9000, overlay_type="meme_popup", overlay_text="Before 9",
                 overlay_start_ms=1100, overlay_duration_ms=700),
            beat(start_ms=300, end_ms=500, source="ai_video"),
        ]))
        with patch.object(app.state, "director_client", model), TestClient(app) as client:
            response = client.post("/v2/direct", json=payload)
        self.assertEqual(response.status_code, 200, response.text)
        result = DirectResponse.model_validate(response.json())
        generate = model.aio.models.generate_content
        generate.assert_awaited_once()
        args = generate.await_args.kwargs
        self.assertEqual(args["model"], "gemini-3.5-flash-lite")
        self.assertIs(args["config"].response_schema, GeminiDirectorPlan)
        self.assertEqual(args["config"].response_mime_type, "application/json")
        parts = args["contents"]
        self.assertEqual(len(parts), 43)
        self.assertIn("face", parts[1].text)
        self.assertEqual(parts[2].inline_data.data, base64.b64decode(payload["reference_face_jpeg_base64"]))
        candidate = payload["candidates"][0]
        for key in ("local_identifier", "duration_ms", "aspect_ratio", "clip_score"):
            self.assertIn(str(candidate[key]), parts[3].text)
        self.assertEqual(parts[4].inline_data.mime_type, "image/jpeg")
        self.assertIn('"candidate_index": 19', parts[-2].text)
        self.assertEqual(result.applied_dna_version, 4)
        first, second = result.beats
        self.assertEqual(first.asset_local_identifier, candidate["local_identifier"])
        self.assertEqual(first.clip_start_ms, 3400)
        self.assertIsNone(first.overlay)
        self.assertIsNone(second.asset_local_identifier)
        self.assertEqual(second.source, "backdrop")
        self.assertEqual((second.start_ms, second.end_ms), (1500, 2900))
        self.assertEqual([c.text for c in result.clauses], ["Coffee first.", "Always."])
        self.assertEqual(result.fulfillment_summary.camera_roll_count, 1)
        self.assertEqual(result.fulfillment_summary.card_count, 0)
        self.assertAlmostEqual(result.fulfillment_summary.estimated_cost_usd, 0.0028)

    def test_bad_request_and_unusable_response(self):
        from api.main import app

        model = gemini(reply())
        payload = fixture("direct_request")
        with patch.object(app.state, "director_client", model), TestClient(app) as client:
            for changes in ({"words": []}, {"reference_face_jpeg_base64": "!bad!"}):
                self.assertEqual(client.post("/v2/direct", json={**payload, **changes}).status_code, 400)
            model.aio.models.generate_content.assert_not_awaited()
            self.assertEqual(client.post("/v2/direct", json=payload).status_code, 502)
            model.aio.models.generate_content.return_value.text = "bad json"
            self.assertEqual(client.post("/v2/direct", json=payload).status_code, 502)

    async def test_kept_ranges_do_not_reintroduce_retakes(self):
        model = gemini(reply([
            beat(end_ms=550, source="text_card"),
            beat(start_ms=1500, end_ms=2100),
            beat(start_ms=2000, end_ms=3000),
        ]))
        result = await vision_director.direct(self.req, model)
        self.assertEqual([c.text for c in result.clauses], ["Coffee", "Always."])
        self.assertEqual(len({c.id for c in result.clauses}), 2)
        self.assertEqual(result.beats[-1].start_ms, 2100)
        for b in result.beats:
            clause = next(c for c in result.clauses if c.id == b.clause_id)
            self.assertTrue(clause.startMs <= b.start_ms < b.end_ms <= clause.endMs)

    async def test_same_clause_drops_retake_and_splits_internal_silence(self):
        self.req.words = [
            WordToken(id=i, text=text, startMs=start, endMs=end)
            for i, (text, start, end) in enumerate([
                ("I", 0, 200), ("tr-", 220, 340), ("tried", 350, 620),
                ("it", 1120, 1420), ("twice", 1921, 2300),
            ])
        ]
        model = gemini(reply([
            beat(end_ms=200), beat(start_ms=350, end_ms=2300),
        ]))
        result = await vision_director.direct(self.req, model)
        ranges = [(0, 200), (350, 620), (1120, 1420), (1921, 2300)]
        self.assertEqual([c.text for c in result.clauses], ["I", "tried", "it", "twice"])
        self.assertEqual([(c.startMs, c.endMs) for c in result.clauses], ranges)
        self.assertEqual([(b.start_ms, b.end_ms) for b in result.beats], ranges)
        self.assertEqual([b.clause_id for b in result.beats], [c.id for c in result.clauses])
        self.assertEqual(len({c.id for c in result.clauses}), 4)

    async def test_duplicate_identifiers_demote_even_across_candidate_indices(self):
        self.req.candidates *= 2
        model = gemini(reply([beat(), beat(candidate_index=1, start_ms=1500, end_ms=2900,
                                          cleaned_text="A rainy city street")]))
        with patch.object(pexels_client, "search_video", return_value="https://stock.test/a.mp4") as stock:
            result = await vision_director.direct(self.req, model)
        self.assertEqual([b.source for b in result.beats], ["camera_roll", "stock_video"])
        self.assertIsNone(result.beats[1].asset_local_identifier)
        self.assertEqual(result.beats[1].clip_start_ms, 0)
        self.assertEqual(stock.await_args.args[1], "A rainy city street")

    async def test_weak_matches_route_to_generation_and_reactions(self):
        self.req.creator_dna.allow_ai_video = True
        self.req.allow_ai_generation, self.req.max_ai_clips = True, 1
        model = gemini(reply([
            beat(visual_confidence=0.64, cleaned_text="Medieval blacksmith hammering a glowing sword"),
            beat(visual_confidence=0, start_ms=1500, end_ms=2900, cleaned_text="12 views, bro"),
        ]))
        with (
            patch.object(fal_client, "generate_video", return_value="https://fal.test/a.mp4") as fal,
            patch.object(meme_client, "search_reaction",
                         return_value=meme_client.Reaction("https://media.test/b.gif", "b")) as meme,
        ):
            result = await vision_director.direct(self.req, model)
        self.assertEqual([b.source for b in result.beats], ["ai_video", "meme_clip"])
        self.assertIn("blacksmith", fal.await_args.args[1])
        self.assertIn("views", meme.await_args.args[1])
        self.assertFalse(any(b.asset_local_identifier for b in result.beats))

    async def test_dropped_ranges_strip_stale_copy_and_split_at_501ms(self):
        text = "90% of people waste actually scratch that 90% of creators burn"
        self.req.words = [
            WordToken(id=i+22, text=t, startMs=i*200, endMs=i*200+200)
            for i, t in enumerate(text.split())
        ] + [WordToken(id=33, text="out", startMs=2701, endMs=3000)]
        response = reply([
            beat(end_ms=2200, cleaned_text=text, visual_prompt="people waste",
                 overlay_type="stat_badge", overlay_text="actually scratch that"),
            beat(start_ms=2701, end_ms=3000, overlay_type="headline_card", overlay_text="people waste"),
        ], dropped_word_start_indices=[0, 4], dropped_word_end_indices=[3, 6])
        result = await vision_director.direct(self.req, gemini(response))
        self.assertEqual([c.text for c in result.clauses], ["90% of creators burn", "out"])
        self.assertEqual([(b.start_ms, b.end_ms) for b in result.beats], [(1400, 2200), (2701, 3000)])
        self.assertFalse(any(b.overlay for b in result.beats))
        for deleted in ("people", "waste", "scratch"):
            self.assertNotIn(deleted, result.model_dump_json())

    async def test_explicit_restart_backstop_and_missing_visual_score(self):
        text = "Listen 90% of people waste actually scratch that 90% of creators burn"
        self.req.words = [
            WordToken(id=i, text=t, startMs=i*200, endMs=i*200+200)
            for i, t in enumerate(text.split())
        ]
        pick = beat(end_ms=2400, overlay_type="callout_card", overlay_text="people waste")
        del pick["visual_confidence"]
        result = await vision_director.direct(self.req, gemini(reply([pick])))
        self.assertEqual([c.text for c in result.clauses], ["Listen", "90% of creators burn"])
        self.assertEqual(result.fulfillment_summary.camera_roll_count, 0)
        self.assertTrue(all(b.overlay is None for b in result.beats))

    async def test_demotion_respects_ai_budget_and_threshold(self):
        self.req.creator_dna.allow_ai_video = True
        self.req.allow_ai_generation, self.req.max_ai_clips = True, 1
        model = gemini(reply([
            beat(end_ms=550, visual_confidence=0.75),
            beat(start_ms=620, cleaned_text="A medieval forge"),
            beat(start_ms=1500, end_ms=2900, cleaned_text="A futuristic city"),
        ]))
        with (
            patch.object(fal_client, "generate_video", return_value="https://fal.test/a.mp4") as fal,
            patch.object(pexels_client, "search_video", return_value="https://stock.test/b.mp4") as stock,
        ):
            result = await vision_director.direct(self.req, model)
        self.assertEqual([b.source for b in result.beats], ["camera_roll", "ai_video", "stock_video"])
        fal.assert_awaited_once()
        self.assertEqual(stock.await_args.args[1], "A futuristic city")

    async def test_long_shot_splits_at_words_without_repeating_copy_or_clip(self):
        self.req.words = [WordToken(id=i, text=str(i), startMs=i*400, endMs=i*400+370) for i in range(23)]
        copy = " ".join(f"word{i}" for i in range(23))
        result = await vision_director.direct(self.req, gemini(reply([beat(end_ms=9200, cleaned_text=copy)])))
        self.assertGreaterEqual(len(result.beats), 3)
        self.assertEqual(result.fulfillment_summary.camera_roll_count, 1)
        self.assertEqual(" ".join(b.cleaned_text for b in result.beats), copy)
        self.assertTrue(all(1800 <= b.end_ms - b.start_ms <= 3500 for b in result.beats))
        self.assertTrue(all(b.start_ms % 400 == 0 for b in result.beats))
        self.assertEqual(len(result.clauses), 1)
        self.assertEqual(result.clauses[0].endMs, 9170)

    async def test_overlay_cap_applies_after_failed_meme_fulfillment(self):
        self.req.creator_dna.overlay_frequency = 0.25
        self.req.words = [WordToken(id=i, text=str(i), startMs=i*1600, endMs=(i+1)*1600) for i in range(8)]
        model = gemini(reply([beat(start_ms=w.startMs, end_ms=w.endMs, source="meme_clip",
                                  overlay_type="callout_card", overlay_text=w.text) for w in self.req.words]))
        result = await vision_director.direct(self.req, model)
        self.assertEqual(sum(b.overlay is not None for b in result.beats), 2)

    async def test_cleaned_text_round_trip_and_legacy_payload(self):
        model = gemini(reply([beat(cleaned_text="15-second video gets 12 views, bro")]))
        result = await vision_director.direct(self.req, model)
        decoded = DirectResponse.model_validate_json(result.model_dump_json())
        self.assertEqual(decoded.beats[0].cleaned_text, "15-second video gets 12 views, bro")
        payload = result.model_dump()
        del payload["beats"][0]["cleaned_text"]
        self.assertIsNone(DirectResponse.model_validate(payload).beats[0].cleaned_text)

    async def test_optional_hooks_and_model_precedence(self):
        template = TemplateBlueprint(
            template_id="quick-reveal", name="Reveal", format="video", category="story",
            description="Quick reveal", target_aspect="9:16", hook_window_ms=1500,
            default_beat_ms=1400, recommended_dna_tags=[], slots=[dict(
                slot_index=0, role="hook", layout="fullscreen", min_ms=1200, max_ms=1800,
                suggested_overlay="stat_badge", suggested_motion="punch_in",
            )],
        )
        vision_director.get_template = Mock(return_value=template)
        vision_director.get_dna = AsyncMock(return_value=self.req.creator_dna.model_copy(update={"version": 5}))
        model = gemini(reply([beat()]))
        os.environ["GEMINI_MODEL"] = "general"
        result = await vision_director.direct(self.req, model)
        self.assertEqual(result.applied_dna_version, 5)
        vision_director.get_dna.assert_awaited_once_with("creator-17")
        args = model.aio.models.generate_content.await_args.kwargs
        self.assertEqual(args["model"], "general")
        self.assertEqual(json.loads(args["contents"][0].text)["template"]["slots"][0]["role"], "hook")
        os.environ["GEMINI_DIRECTOR_MODEL"] = "special"
        await vision_director.direct(self.req, model)
        self.assertEqual(model.aio.models.generate_content.await_args.kwargs["model"], "special")

    async def test_short_pause_stays_in_clause_and_likeness_does_not_spend_budget(self):
        self.req.creator_dna.allow_ai_video = True
        self.req.allow_ai_generation, self.req.max_ai_clips = True, 1
        model = gemini(reply([
            beat(end_ms=550, source="ai_video", visual_prompt="A selfie of the creator"),
            beat(start_ms=620, source="ai_video", visual_prompt="Steam rising from coffee"),
        ]))
        with patch.object(fal_client, "generate_video", return_value="https://fal.test/a.mp4") as fal:
            result = await vision_director.direct(self.req, model)
        fal.assert_awaited_once()
        self.assertEqual(fal.await_args.args[1], "Steam rising from coffee")
        self.assertEqual([c.text for c in result.clauses], ["Coffee first."])
        self.assertEqual(result.beats[0].source, "backdrop")

    async def test_unconfigured_reactions_and_missing_token_metadata(self):
        response = reply([beat(source="meme_clip", overlay_type="sticker")])
        response.usage_metadata = None
        result = await vision_director.direct(self.req, gemini(response))
        self.assertEqual(result.beats[0].source, "backdrop")
        self.assertIsNone(result.beats[0].overlay)
        self.assertGreater(result.fulfillment_summary.estimated_cost_usd, 0)

    async def test_ai_disabled_or_capped_before_generation(self):
        model = gemini(reply([
            beat(source="ai_video"), beat(source="ai_video", start_ms=1500, end_ms=2900),
        ]))
        self.req.max_ai_clips = 1
        with patch.object(fal_client, "generate_video", return_value="https://fal.test/a.mp4") as fal:
            disabled = await vision_director.direct(self.req, model)
            fal.assert_not_awaited()
            self.assertEqual(disabled.fulfillment_summary.card_count, 0)
            self.req.creator_dna.allow_ai_video = True
            self.req.allow_ai_generation = True
            enabled = await vision_director.direct(self.req, model)
            fal.assert_awaited_once()
        self.assertEqual(enabled.fulfillment_summary.ai_video_count, 1)
        self.assertAlmostEqual(enabled.fulfillment_summary.estimated_cost_usd, 0.1228)
        self.assertEqual(enabled.beats[-1].source, "backdrop")

    async def test_carousel_only_resolves_visible_slides(self):
        self.req.output_format = OutputFormat.carousel
        self.req.creator_dna.allow_ai_video = True
        self.req.allow_ai_generation, self.req.max_ai_clips = True, 1
        slide = fixture("direct_response")["carousel_slides"][0]
        slides = [{**slide, "index": i, "source": "ai_video"} for i in reversed(range(9))]
        slides[-1].update(source="camera_roll", candidate_index=0)
        model = gemini(reply([beat(source="ai_video")], slides))
        with patch.object(fal_client, "generate_video", return_value="https://fal.test/a.mp4") as fal:
            result = await vision_director.direct(self.req, model)
            fal.assert_awaited_once()
        self.assertFalse(result.beats)
        self.assertEqual([s.index for s in result.carousel_slides], list(range(8)))
        self.assertEqual(result.carousel_slides[0].asset_local_identifier, "coffee-01/L0/001")
        self.assertEqual(result.fulfillment_summary.card_count, 0)
        self.assertEqual(result.fulfillment_summary.ai_video_count, 1)
        with self.assertRaises(vision_director.DirectorError):
            await vision_director.direct(self.req, gemini(reply(slides=slides[:4])))


class ProviderTests(OfflineTest):
    async def test_direct_and_queued_fal(self):
        os.environ["FAL_KEY"] = "  test-fal \n"
        queue = "https://queue.fal.run/example/model/requests/abc"
        url = "https://media.test/generated.mp4"
        replies = iter([
            {"video": {"url": url}},
            {"request_id": "abc", "status_url": queue + "/status", "response_url": queue},
            {"status": "IN_PROGRESS"}, {"status": "COMPLETED"}, {"video": {"url": url}},
        ])
        requests = []

        def handle(request):
            requests.append(request)
            return httpx.Response(200, json=next(replies))

        async with httpx.AsyncClient(transport=httpx.MockTransport(handle)) as client:
            self.assertEqual(await fal_client.generate_video(client, "pour"), url)
            os.environ["FAL_VIDEO_MODEL"] = " /example/model/ \n"
            with patch("api.fulfillment.fal_client.asyncio.sleep", new_callable=AsyncMock):
                self.assertEqual(await fal_client.generate_video(client, "pour"), url)
            os.environ["FAL_KEY"] = " \t"
            self.assertIsNone(await fal_client.generate_video(client, "pour"))
        self.assertEqual(str(requests[0].url), "https://fal.run/minimax/h3-max-turbo/text-to-video")
        for request in requests:
            self.assertEqual(request.headers["Authorization"], "Key test-fal")
        self.assertEqual(requests[0].extensions["timeout"]["read"], 12)
        body = json.loads(requests[0].content)
        self.assertEqual(body, {
            "prompt": "Faceless POV or scenery only. No faces or likenesses. pour",
            "aspect_ratio": "9:16", "duration": 3, "resolution": "768P", "prompt_expansion_mode": "disabled",
        })
        self.assertEqual(str(requests[1].url), "https://fal.run/example/model")
        self.assertEqual(json.loads(requests[1].content), {"prompt": body["prompt"], "aspect_ratio": "9:16"})
        self.assertEqual([str(r.url) for r in requests[2:]], [queue + "/status"] * 2 + [queue])

    async def test_waterfall_logs_http_details_and_keeps_falling_back(self):
        os.environ.update(FAL_KEY="test-fal", PEXELS_API_KEY="test-stock")
        slide = CarouselSlide(index=0, headline="A", body="B", source="ai_video",
                              visual_prompt="private query", overlay_style="clean_bold")
        detail = "invalid input".ljust(300, "x")

        def handle(request):
            if request.url.host == "fal.run":
                return httpx.Response(422, text=detail + "truncated")
            return httpx.Response(403, text="denied test-stock")

        client = httpx.AsyncClient(transport=httpx.MockTransport(handle))
        with patch.object(httpx, "AsyncClient", return_value=client), self.assertLogs(
            "api.fulfillment", level="WARNING"
        ) as logs:
            summary = await waterfall.fulfill([], [slide], humor=None, creator_dna=CreatorDNA(allow_ai_video=True), input_tokens=0, output_tokens=0)
        self.assertEqual(summary.card_count, 0)
        fal, stock = logs.output
        self.assertIn("fal lookup failed HTTP 422", fal)
        self.assertIn("https://fal.run/minimax/h3-max-turbo/text-to-video", fal)
        self.assertIn(detail, fal)
        self.assertNotIn("truncated", fal)
        self.assertIn("pexels lookup failed HTTP 403", stock)
        self.assertIn("https://api.pexels.com/v1/videos/search", stock)
        self.assertIn("denied", stock)
        self.assertNotIn("test-stock", stock)
        self.assertNotIn("private", stock)

    async def test_timeout_to_portrait_stock_then_backdrop(self):
        os.environ.update(FAL_KEY="test-fal", PEXELS_API_KEY="test-stock")
        requests = []
        files = [
            {"width": w, "height": h, "file_type": fmt, "link": f"https://video.test/{i}"}
            for i, (w, h, fmt) in enumerate([
                (1920, 1080, "video/mp4"), (1080, 1920, "video/webm"),
                (360, 640, "video/mp4"), (1080, 1920, "video/mp4"),
            ])
        ]

        async def handle(request):
            requests.append(request)
            if request.url.host == "fal.run":
                await asyncio.Event().wait()
            return httpx.Response(200, json={"videos": [{"video_files": files}]})

        self.req.creator_dna.allow_ai_video = True
        self.req.allow_ai_generation, self.req.max_ai_clips = True, 1
        model = gemini(reply([beat(source="ai_video")]))
        client = httpx.AsyncClient(transport=httpx.MockTransport(handle))
        with patch.object(fal_client, "TIMEOUT", 0.02), patch.object(httpx, "AsyncClient", return_value=client):
            result = await asyncio.wait_for(vision_director.direct(self.req, model), 1)
        self.assertEqual(result.beats[0].remote_asset_url, "https://video.test/3")
        self.assertEqual(result.fulfillment_summary.stock_count, 1)
        self.assertAlmostEqual(result.fulfillment_summary.estimated_cost_usd, 0.0028)
        self.assertEqual(requests[-1].url.params["orientation"], "portrait")
        self.assertEqual(requests[-1].url.params["query"], "pour over coffee")
        self.assertEqual(requests[-1].extensions["timeout"]["read"], 5)
        files.clear()
        os.environ["FAL_KEY"] = ""
        client = httpx.AsyncClient(transport=httpx.MockTransport(handle))
        with patch.object(httpx, "AsyncClient", return_value=client):
            result = await vision_director.direct(self.req, model)
        self.assertEqual(result.fulfillment_summary.card_count, 0)
        self.assertIsNone(result.beats[0].remote_asset_url)

    async def test_reaction_lookup_order_and_sticker_urls(self):
        os.environ.update(KLIPY_API_KEY="test-klipy", GIPHY_API_KEY="test-giphy")
        meme_client.search_zeitgeist = Mock(return_value=[
            {"kind": "sound_trope", "asset_url": "https://local.test/sound"},
            {"kind": "reaction_gif", "item_id": "yawn", "asset_url": "https://local.test/yawn.gif"},
        ])
        requests = []

        def handle(request):
            requests.append(request)
            if request.url.host == "api.klipy.com":
                if "/stickers/" in request.url.path:
                    return httpx.Response(503)
                files = {"md": {"gif": {"url": "https://klipy.test/yawn.gif"}}}
                return httpx.Response(200, json={"data": {"data": [{"id": 7, "file": files}]}})
            images = {"original": {"url": "https://giphy.test/yawn.gif"}}
            return httpx.Response(200, json={"data": [{"id": "abc", "images": images}]})

        async with httpx.AsyncClient(transport=httpx.MockTransport(handle)) as client:
            local = await meme_client.search_reaction(client, "tired")
            self.assertEqual(local.meme_id, "yawn")
            self.assertFalse(requests)
            meme_client.search_zeitgeist = None
            self.assertEqual((await meme_client.search_reaction(client, "tired")).meme_id, "7")
            self.assertIsNone(await meme_client.search_reaction(client, "tired", sticker=True))
            self.assertTrue(all(r.url.host == "api.klipy.com" for r in requests))
            os.environ["ALLOW_SERVER_GIPHY"] = "true"
            sticker = await meme_client.search_reaction(client, "tired", sticker=True)
            self.assertEqual(sticker.url, "https://giphy.test/yawn.gif")
        self.assertEqual(requests[-1].url.path, "/v1/stickers/search")
        self.assertEqual(requests[-1].extensions["timeout"]["read"], 4)

    async def test_seed_resolves_title_and_tags_to_secure_klipy_media(self):
        os.environ["KLIPY_API_KEY"] = "test"
        meme_client.search_zeitgeist = Mock(return_value=[{
            "kind": "reaction_gif", "item_id": "blink", "asset_url": "cutroll://seed/blink",
            "title": "Slow blink", "tags": ["awkward", "reaction", "pause", "other"],
        }])
        requests = []
        def handle(request):
            requests.append(request)
            files = {"md": {"gif": {"url": "http://bad.test/a.gif"},
                            "mp4": {"url": "https://media.test/a.mp4"}}}
            return httpx.Response(200, json={"data": {"data": [{"file": files}]}})
        async with httpx.AsyncClient(transport=httpx.MockTransport(handle)) as client:
            match = await meme_client.search_reaction(client, "confused")
        self.assertEqual(match, meme_client.Reaction("https://media.test/a.mp4", "blink"))
        self.assertEqual(requests[0].url.params["q"], "Slow blink awkward reaction pause")

    async def test_parallel_beats_slides_and_camera_roll_overlay(self):
        # A sequential implementation cannot pass the barrier.
        entered = []
        ready = asyncio.Event()

        async def lookup(client, query, **kwargs):
            entered.append(query)
            if len(entered) == 4:
                ready.set()
            await ready.wait()
            if "humor" in kwargs:
                return meme_client.Reaction("https://media.test/yawn.gif", "yawn")
            return "https://media.test/file.mp4"

        result = DirectResponse.model_validate(fixture("direct_response"))
        result.beats[0].overlay.asset_url = None
        result.beats[1].remote_asset_url = None
        slides = [CarouselSlide(index=i, headline="A", body="B", source=source,
                                visual_prompt="C", overlay_style="clean_bold")
                  for i, source in enumerate(["meme_clip", "ai_video"])]
        with (
            patch.object(meme_client, "search_reaction", side_effect=lookup),
            patch.object(fal_client, "generate_video", side_effect=lookup),
            patch.object(pexels_client, "search_video", side_effect=lookup),
        ):
            summary = await asyncio.wait_for(waterfall.fulfill(
                result.beats, slides, humor=None, creator_dna=CreatorDNA(allow_ai_video=True), input_tokens=0, output_tokens=0,
            ), 2)
        self.assertEqual(len(entered), 4)
        self.assertEqual(result.beats[0].overlay.asset_url, "https://media.test/yawn.gif")
        self.assertEqual((summary.camera_roll_count, summary.ai_video_count,
                          summary.stock_count, summary.meme_count), (1, 1, 1, 1))

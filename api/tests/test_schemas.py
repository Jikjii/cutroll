import json
import os
import unittest
from pathlib import Path
from unittest.mock import patch

from fastapi.testclient import TestClient
from pydantic import ValidationError

from api import schemas


CONTRACTS = Path(__file__).resolve().parents[2] / "contracts"


def fixture(name):
    return json.loads((CONTRACTS / f"v2_{name}.fixture.json").read_text(encoding="utf-8"))


class ContractTests(unittest.TestCase):
    def test_round_trip_fixtures(self):
        for name, model in (
            ("creator_dna", schemas.CreatorDNA),
            ("direct_request", schemas.DirectRequest),
            ("direct_response", schemas.DirectResponse),
        ):
            with self.subTest(name=name):
                payload = fixture(name)
                value = model.model_validate_json(json.dumps(payload))
                self.assertEqual(json.loads(value.model_dump_json()), payload)
                self.assertEqual(model.model_validate_json(value.model_dump_json()), value)

    def test_defaults_and_additive_fields(self):
        request = schemas.DirectRequest.model_validate(
            {"words": [], "mode": "voiceover_broll", "future_option": True}
        )
        self.assertEqual(request.output_format, schemas.OutputFormat.video)
        self.assertEqual(request.candidates, [])
        self.assertTrue(request.allow_ai_generation)
        self.assertEqual(request.max_ai_clips, 3)
        overlay = schemas.BeatOverlay(type="sticker")
        self.assertEqual(overlay.position, schemas.OverlayPosition.top)
        self.assertEqual((overlay.start_offset_ms, overlay.duration_ms), (0, 1200))
        response = fixture("direct_response")
        del response["version"], response["carousel_slides"], response["beats"][0]["clip_start_ms"]
        decoded = schemas.DirectResponse.model_validate(response)
        self.assertEqual(decoded.version, "2.0")
        self.assertEqual(decoded.carousel_slides, [])
        self.assertEqual(decoded.beats[0].clip_start_ms, 0)

    def test_gemini_schemas(self):
        forbidden = {
            "oneOf", "anyOf", "discriminator", "minimum", "maximum",
            "exclusiveMinimum", "exclusiveMaximum", "minItems", "maxItems",
            "minLength", "maxLength",
        }

        def check(node, definitions):
            if isinstance(node, dict):
                self.assertFalse(forbidden.intersection(node), node)
                if "$ref" in node:
                    self.assertIn(node["$ref"].removeprefix("#/$defs/"), definitions)
                for child in node.values():
                    check(child, definitions)
            elif isinstance(node, list):
                for child in node:
                    check(child, definitions)

        for model in (schemas.GeminiDirectorPlan, schemas.GeminiDNADraft):
            with self.subTest(model=model):
                schema = model.model_json_schema()
                self.assertEqual(schema["type"], "object")
                self.assertEqual(set(schema["properties"]), set(model.model_fields))
                check(schema, schema.get("$defs", {}))

    def test_gemini_bounds_are_enforced_in_python(self):
        dna = fixture("creator_dna")
        schemas.GeminiDNADraft.model_validate(dna)
        for key, value in (("avg_shot_ms", 0), ("meme_density", -0.1), ("overlay_frequency", 1.1)):
            with self.subTest(key=key), self.assertRaises(ValidationError):
                schemas.GeminiDNADraft.model_validate({**dna, key: value})

        beat = fixture("direct_response")["beats"][0]
        beat.update(overlay_type="none", candidate_index=None)
        schemas.GeminiBeatDecision.model_validate(beat)
        for key, value in (("end_ms", 0), ("confidence", 2), ("candidate_index", -1)):
            with self.subTest(key=key), self.assertRaises(ValidationError):
                schemas.GeminiBeatDecision.model_validate({**beat, key: value})

    @patch.dict(os.environ, GEMINI_API_KEY="test-only")
    def test_v1_app_and_edl(self):
        from api import main

        for name in ("WordToken", "EDLRequest", "EDLClause", "EDLResponse"):
            self.assertIs(getattr(main, name), getattr(schemas, name))

        payload = {"words": fixture("direct_request")["words"], "mode": "voiceover_broll", "targetSec": 15}
        result = {"clauses": fixture("direct_response")["clauses"]}
        with TestClient(main.app) as client, patch.object(main, "client") as gemini:
            generate = gemini.models.generate_content
            generate.return_value.text = json.dumps(result)
            self.assertEqual(client.get("/health").json()["status"], "ok")
            self.assertEqual(client.post("/v1/edl", json={**payload, "targetSec": 4}).status_code, 422)
            self.assertEqual(client.post("/v1/edl", json={**payload, "words": []}).status_code, 400)
            self.assertEqual(client.post("/v1/edl", json=payload).json(), result)
            generate.assert_called_once()
            self.assertIs(generate.call_args.kwargs["config"].response_schema, schemas.EDLResponse)

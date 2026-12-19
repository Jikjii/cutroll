import os

from fastapi import FastAPI, HTTPException
from google import genai
from google.genai import types

if not __package__:  # Render runs uvicorn main:app from api/.
    import sys
    from pathlib import Path

    sys.path.insert(0, str(Path(__file__).resolve().parent.parent))

from api.director_router import router as director_router
from api.dna.router import router as dna_router
from api.personalization_router import router as personalization_router
from api.schemas import EDLClause, EDLRequest, EDLResponse, WordToken

app = FastAPI(title="CutRoll EDL Engine")
client = genai.Client(api_key=os.environ["GEMINI_API_KEY"])
MODEL_NAME = os.getenv("EDL_MODEL", "gemini-3.5-flash-lite")

app.state.director_client = client
app.include_router(director_router)
app.include_router(dna_router)
app.include_router(personalization_router)


SYSTEM_PROMPT = """You are a ruthless short-form video editor producing structured Edit Decision Lists (EDLs).
Given timestamped spoken words:
1. Group words into natural spoken clauses using exact startMs from the first word and endMs from the last word.
2. Mark false starts, stumbles, and earlier repeated takes as isRetake=true (keep the final clean take).
3. Assign role:
   - 'hook': opening attention-grabbing line(s)
   - 'cta': closing payoff or call-to-action
   - 'body': everything between
4. Assign priority 1-10 (10 = essential punchline/hook/CTA, 1 = tangent or fluff that can be cut to hit targetSec).
5. Generate visualQuery (3-7 concrete visual words like "person pouring iced coffee on desk" or "close up typing on laptop at night") for MobileCLIP B-roll search:
   - If mode == "voiceover_broll": EVERY kept clause MUST have a distinct concrete visualQuery.
   - If mode == "talking_broll": add a visualQuery on ~40-50% of body clauses where B-roll reinforces what is spoken; leave null on hook/CTA talking-head moments.
Never invent timestamps outside the input word list."""


@app.get("/health")
async def health():
    return {"status": "ok", "model": MODEL_NAME}


@app.post("/edl", response_model=EDLResponse)
@app.post("/v1/edl", response_model=EDLResponse)
async def build_edl(req: EDLRequest):
    if not req.words:
        raise HTTPException(status_code=400, detail="words cannot be empty")

    transcript_lines = "\n".join(
        f"{w.id}|{w.startMs}|{w.endMs}|{w.text}" for w in req.words
    )
    user_prompt = (
        f"mode: {req.mode}\n"
        f"targetSec: {req.targetSec}\n"
        f"words (id|startMs|endMs|text):\n{transcript_lines}"
    )

    resp = client.models.generate_content(
        model=MODEL_NAME,
        contents=user_prompt,
        config=types.GenerateContentConfig(
            system_instruction=SYSTEM_PROMPT,
            response_mime_type="application/json",
            response_schema=EDLResponse,
            temperature=0.2,
        ),
    )
    return EDLResponse.model_validate_json(resp.text)

import logging
import shutil
from pathlib import Path
from tempfile import TemporaryDirectory

from fastapi import APIRouter, File, Form, HTTPException, Request, UploadFile
from starlette.concurrency import run_in_threadpool

from . import cache, ingest, media
from .analyzer import DNAAnalysis, analyze_clips

router = APIRouter()
logger = logging.getLogger("uvicorn.error")


def _uploads(files: list[UploadFile], directory: Path) -> list[media.Clip]:
    clips = []
    for index, file in enumerate(files):
        suffix = Path(file.filename or "").suffix.lower()
        if suffix not in {".mp4", ".mov"} or not file.size:
            raise HTTPException(422, "Choose a non-empty .mp4 or .mov video from Photos.")
        if file.size > ingest.MAX_BYTES:
            raise HTTPException(413, "Choose videos under 100 MB each, or trim them in Photos.")
        path = directory / f"reference-{index}{suffix}"
        with path.open("wb") as output:
            shutil.copyfileobj(file.file, output)
        clips.append(media.measure(path))
    return clips


@router.post("/v2/dna/analyze", openapi_extra={"requestBody": {"content": {
    "application/json": {"schema": {"type": "object", "required": ["tiktok_input"],
                                    "properties": {"tiktok_input": {"type": "string"},
                                                   "force_refresh": {"type": "boolean", "default": False}}}}
}}})
async def analyze(request: Request, tiktok_input: str | None = Form(None),
                  files: list[UploadFile] | None = File(None),
                  force_refresh: bool = Form(False)) -> DNAAnalysis:
    if request.headers.get("content-type", "").split(";")[0].lower() == "application/json":
        try:
            body = await request.json()
        except ValueError as exc:
            raise HTTPException(422, "Invalid JSON.") from exc
        if not isinstance(body, dict) or not isinstance(body.get("tiktok_input"), str) or "files" in body:
            raise HTTPException(422, "Provide a TikTok @handle or video link.")
        tiktok_input = body["tiktok_input"]
        force_refresh = body.get("force_refresh", False)
        if not isinstance(force_refresh, bool):
            raise HTTPException(422, "force_refresh must be a boolean.")

    if bool(tiktok_input) == bool(files) or len(files or []) > 3:
        raise HTTPException(422, "Provide a TikTok handle or link, or upload 1–3 videos.")
    source = ingest.tiktok_source(tiktok_input) if tiktok_input else None
    if source and not force_refresh:
        cached = await run_in_threadpool(cache.get, source.cache_key)
        if cached:
            logger.info("DNA ingest path=cache_hit")
            return cached

    if not all(shutil.which(tool) for tool in ("ffmpeg", "ffprobe")):
        raise HTTPException(503, "Video analysis is temporarily unavailable. The server needs ffmpeg and ffprobe.")
    with TemporaryDirectory(prefix="cutroll-dna-") as tmp:
        if source:
            clips, provider, profile = await ingest.fetch(source, Path(tmp))
        else:
            clips = await run_in_threadpool(_uploads, files, Path(tmp))
            provider = "upload"
            profile = ingest.Profile()
    logger.info("DNA ingest path=%s", provider)
    result = await run_in_threadpool(analyze_clips, clips, (source.name if source else None) or profile.name, profile)
    if source:
        await run_in_threadpool(cache.put, source.cache_key, result)
    return result

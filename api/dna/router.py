import shutil
from pathlib import Path
from tempfile import TemporaryDirectory

from fastapi import APIRouter, File, Form, HTTPException, Request, UploadFile
from starlette.concurrency import run_in_threadpool

from . import media
from .analyzer import DNAAnalysis, analyze_clips

router = APIRouter()
MAX_UPLOAD = 100 * 1024 * 1024


def _analyze(tiktok_input: str | None, files: list[UploadFile]) -> DNAAnalysis:
    if bool(tiktok_input) == bool(files) or len(files) > 3:
        raise HTTPException(422, "Provide a TikTok handle or link, or upload 1–3 videos.")
    if not all(shutil.which(tool) for tool in ("ffmpeg", "ffprobe")):
        raise HTTPException(503, "Video analysis is temporarily unavailable. The server needs ffmpeg and ffprobe.")

    with TemporaryDirectory(prefix="cutroll-dna-") as tmp:
        directory = Path(tmp)
        name = None
        if tiktok_input:
            url, name = media.tiktok_source(tiktok_input)
            paths = media.download(url, directory)
        else:
            paths = []
            for index, file in enumerate(files):
                suffix = Path(file.filename or "").suffix.lower()
                if suffix not in {".mp4", ".mov"} or not file.size:
                    raise HTTPException(422, "Choose a non-empty .mp4 or .mov video from Photos.")
                if file.size > MAX_UPLOAD:
                    raise HTTPException(413, "Choose videos under 100 MB each, or trim them in Photos.")
                path = directory / f"reference-{index}{suffix}"
                with path.open("wb") as output:
                    shutil.copyfileobj(file.file, output)
                paths.append(path)
        clips = [media.measure(path) for path in paths]
    return analyze_clips(clips, name)


@router.post("/v2/dna/analyze", openapi_extra={"requestBody": {"content": {
    "application/json": {"schema": {"type": "object", "required": ["tiktok_input"],
                                    "properties": {"tiktok_input": {"type": "string"}}}}
}}})
async def analyze(request: Request, tiktok_input: str | None = Form(None),
                  files: list[UploadFile] | None = File(None)) -> DNAAnalysis:
    if request.headers.get("content-type", "").split(";")[0].lower() == "application/json":
        try:
            body = await request.json()
        except ValueError as exc:
            raise HTTPException(422, "Invalid JSON.") from exc
        if not isinstance(body, dict) or not isinstance(body.get("tiktok_input"), str) or "files" in body:
            raise HTTPException(422, "Provide a TikTok @handle or video link.")
        tiktok_input = body["tiktok_input"]
    return await run_in_threadpool(_analyze, tiktok_input, files or [])

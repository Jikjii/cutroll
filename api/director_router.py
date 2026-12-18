"""Cloud director endpoint, independent of the v1 EDL handler."""

import logging

from fastapi import APIRouter, HTTPException, Request
from pydantic import ValidationError

from api.director.vision_director import DirectorError, direct, validation_errors
from api.schemas import DirectRequest, DirectResponse

router = APIRouter()


@router.post("/v2/direct", response_model=DirectResponse)
async def build_direct(req: DirectRequest, request: Request) -> DirectResponse:
    if not req.words:
        raise HTTPException(status_code=400, detail="words cannot be empty")
    try:
        return await direct(req, request.app.state.director_client)
    except DirectorError as exc:
        raise HTTPException(status_code=502, detail=str(exc)) from exc
    except ValidationError as exc:
        # Validation during projection is an upstream failure, not bad request data.
        logging.getLogger(__name__).warning("Invalid director output: %s", validation_errors(exc))
        raise HTTPException(status_code=502, detail="Director produced invalid output") from exc
    except ValueError as exc:
        raise HTTPException(status_code=400, detail="Invalid director input") from exc

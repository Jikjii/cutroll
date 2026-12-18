import json

from .store import _update, list_starter_presets

if "." in __package__:
    from ..schemas import ProfileFeedbackRequest, ProfileFeedbackResponse
else:
    from schemas import ProfileFeedbackRequest, ProfileFeedbackResponse


def _default(profile_id):
    presets = list_starter_presets()
    for preset in presets:
        if preset.profile_id == profile_id:
            return preset
    return presets[0].model_copy(update={"profile_id": profile_id, "display_name": profile_id})


def _repeat_swap(db, req):
    # An export confirms the current order and resets earlier rejection signals.
    rows = db.execute(
        "SELECT body FROM profile_feedback WHERE profile_id = ? ORDER BY id DESC",
        (req.profile_id,),
    )
    for (body,) in rows:
        previous = json.loads(body)
        if previous["event_type"] == "exported":
            break
        if previous["event_type"] == "swapped_beat" and previous["source"] == req.source:
            return True
    return False


def apply_feedback(req: ProfileFeedbackRequest) -> ProfileFeedbackResponse:
    summary = ""

    def learn(current, db):
        nonlocal summary
        base = current or req.current_dna or _default(req.profile_id)
        # A starter may still carry its shared preset ID. Learn under the install ID.
        dna = base.model_copy(deep=True, update={"profile_id": req.profile_id})
        dna.version += 1
        sources = dna.preferred_sources
        tag = None
        match req.event_type:
            case "exported":
                if req.source:
                    if req.source in sources:
                        sources.remove(req.source)
                    sources.insert(0, req.source)
                summary = "Confirmed source order: " + ", ".join(s.value for s in sources)
            case "swapped_beat":
                summary = "Try another beat."
                if req.source:
                    summary = f"Use less {req.source.value}."
                    if req.source in sources and _repeat_swap(db, req):
                        i = sources.index(req.source)
                        sources.insert(i + 1, sources.pop(i))
            case "deleted_overlay":
                dna.overlay_frequency = max(0, round(dna.overlay_frequency - 0.08, 4))
                tag = req.overlay_type.value if req.overlay_type and req.overlay_type != "none" else None
                summary = f"Reduce overlays to {dna.overlay_frequency:.0%}."
            case "rejected_meme":
                dna.meme_density = max(0, round(dna.meme_density - 0.10, 4))
                tag = req.meme_id or req.notes
                summary = f"Reduce memes to {dna.meme_density:.0%}."
            case "changed_caption_style":
                if req.caption_style:
                    dna.caption_style = req.caption_style
                summary = f"Caption style: {dna.caption_style.value}."
            case "changed_template":
                summary = f"Prefer template {req.template_id}." if req.template_id else "Template changed."

        if tag and tag.strip() and tag.strip().casefold() not in {t.casefold() for t in dna.avoid_tags}:
            dna.avoid_tags.append(tag.strip())
        if req.event_type in ("swapped_beat", "changed_template", "deleted_overlay"):
            note = " ".join(filter(None, [summary, req.notes]))[:240]
            lines = dna.pacing_notes.splitlines()
            if note not in lines:
                dna.pacing_notes = "\n".join([*lines, note])[-2000:]
        return dna

    dna = _update(req.profile_id, learn, req)
    return ProfileFeedbackResponse(dna=dna, applied_delta_summary=summary)

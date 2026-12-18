"""Short-lived SQLite connections shared by the personalization services."""

import os
import sqlite3
from pathlib import Path

from api.director.models import retention_presets

if "." in __package__:
    from ..schemas import CreatorDNA, ProfileFeedbackRequest
else:
    from schemas import CreatorDNA, ProfileFeedbackRequest


def connect() -> sqlite3.Connection:
    path = Path(os.getenv("CUTROLL_DB_PATH", "/tmp/cutroll_v2.db"))
    path.parent.mkdir(parents=True, exist_ok=True)
    db = sqlite3.connect(path, timeout=10)
    try:
        db.executescript("""
            CREATE TABLE IF NOT EXISTS creator_dna (
                profile_id TEXT PRIMARY KEY, body TEXT NOT NULL
            );
            CREATE TABLE IF NOT EXISTS profile_feedback (
                id INTEGER PRIMARY KEY, profile_id TEXT NOT NULL,
                version INTEGER NOT NULL, body TEXT NOT NULL,
                created_at TEXT DEFAULT CURRENT_TIMESTAMP
            );
            CREATE INDEX IF NOT EXISTS feedback_by_profile
                ON profile_feedback(profile_id, id);
            CREATE TABLE IF NOT EXISTS zeitgeist (
                item_id TEXT PRIMARY KEY, body TEXT NOT NULL
            );
        """)
        return db
    except Exception:
        db.close()
        raise


def _read(db, profile_id):
    row = db.execute("SELECT body FROM creator_dna WHERE profile_id = ?", (profile_id,)).fetchone()
    return CreatorDNA.model_validate_json(row[0]) if row else None


def get_dna(profile_id: str) -> CreatorDNA | None:
    db = connect()
    try:
        return _read(db, profile_id)
    finally:
        db.close()


def upsert_dna(dna: CreatorDNA) -> CreatorDNA:
    return _update(dna.profile_id, lambda current, db: dna)


def _update(profile_id: str, transform, event: ProfileFeedbackRequest | None = None) -> CreatorDNA:
    # Serialize read-modify-write so simultaneous edits cannot lose a version.
    db = connect()
    try:
        with db:
            db.execute("BEGIN IMMEDIATE")
            current = _read(db, profile_id)
            dna = transform(current, db)
            if current:
                dna.version = max(current.version + 1, dna.version)
            db.execute(
                "INSERT INTO creator_dna VALUES (?, ?) ON CONFLICT(profile_id) "
                "DO UPDATE SET body = excluded.body", (profile_id, dna.model_dump_json())
            )
            if event:
                db.execute(
                    "INSERT INTO profile_feedback(profile_id, version, body) VALUES (?, ?, ?)",
                    (profile_id, dna.version, event.model_dump_json(exclude={"current_dna"})),
                )
        return dna
    finally:
        db.close()


def list_starter_presets() -> list[CreatorDNA]:
    return [
        CreatorDNA(
            profile_id="founder_vlog", display_name="Founder Vlog",
            avg_shot_ms=1650, cut_energy="fast", humor_style="founder_direct",
            meme_density=0.08, overlay_frequency=0.55, caption_style="clean_bold",
            visual_vibe="Daylight desk shots, handheld demos and crisp metrics.",
            pacing_notes="Lead with the result. Cut to proof on each number.",
            preferred_sources=["talking_head", "camera_roll", "text_card"],
            avoid_tags=["slapstick", "glitch"],
        ),
        CreatorDNA(
            profile_id="deadpan_storytime", display_name="Deadpan Storytime",
            avg_shot_ms=2900, cut_energy="balanced", humor_style="dry_deadpan",
            meme_density=0.22, overlay_frequency=0.24, caption_style="minimal_sub",
            visual_vibe="Locked eye-level close-up with muted reaction inserts.",
            pacing_notes="Leave half a beat of silence after the reveal.",
            preferred_sources=["talking_head", "meme_clip", "camera_roll"],
            avoid_tags=["airhorn", "flashing"],
        ),
        CreatorDNA(
            profile_id="luxury_minimal", display_name="Luxury Minimal",
            avg_shot_ms=3800, cut_energy="calm", humor_style="luxury_minimal",
            meme_density=0, overlay_frequency=0.09, caption_style="editorial_serif",
            visual_vibe="Soft shadows, tactile details and negative space.",
            pacing_notes="Hold on texture. Match cuts on movement and light.",
            preferred_sources=["camera_roll", "stock_video"],
            avoid_tags=["glitch", "sticker", "meme_popup"],
        ),
        CreatorDNA(
            profile_id="chaotic_commentary", display_name="Chaotic Commentary",
            avg_shot_ms=950, cut_energy="hyper", humor_style="chaotic_storytime",
            meme_density=0.72, overlay_frequency=0.8, caption_style="kinetic_pop",
            visual_vibe="Handheld punch-ins, freeze frames and loud type.",
            pacing_notes="Interrupt the setup with reactions. Snap back for the payoff.",
            preferred_sources=["meme_clip", "talking_head", "camera_roll"],
            avoid_tags=["slow_fade"],
        ),
        *retention_presets(),
    ]

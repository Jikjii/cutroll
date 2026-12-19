"""Shared public TikTok analyses. Both stores use UTC timestamps without a zone."""

import logging
import os
import sqlite3
from contextlib import closing
from datetime import datetime, timedelta, timezone
from pathlib import Path
from threading import Lock

from .analyzer import Breakdown, CreatorDNA, DNAAnalysis

logger = logging.getLogger(__name__)
SQLITE_PATH = Path(__file__).with_name(".dna_cache.sqlite3")
TTL = timedelta(days=14)
_SCHEMA = """
    CREATE TABLE IF NOT EXISTS creator_dna_cache (
        cache_key TEXT PRIMARY KEY, dna_json TEXT NOT NULL, breakdown_json TEXT NOT NULL,
        created_at TIMESTAMP NOT NULL, expires_at TIMESTAMP NOT NULL
    )
"""
_pool = None
_lock = Lock()


def _postgres(url: str):
    # Keep warm reads to one round trip. Local SQLite runs need no Postgres driver.
    global _pool
    with _lock:
        if _pool is None:
            from psycopg_pool import ConnectionPool

            pool = ConnectionPool(url, min_size=1, max_size=4, timeout=3,
                                  kwargs={"autocommit": True, "connect_timeout": 3,
                                          "options": "-c statement_timeout=3000"})
            try:
                with pool.connection() as db:
                    db.execute(_SCHEMA)
            except Exception:
                pool.close()
                raise
            _pool = pool
        return _pool


def _execute(sql: str, params: tuple):
    url = os.getenv("DATABASE_URL")
    if url:
        with _postgres(url).connection() as db:
            return db.execute(sql, params).fetchone()
    with closing(sqlite3.connect(SQLITE_PATH, timeout=2)) as db, db:
        db.execute(_SCHEMA)
        return db.execute(sql.replace("%s", "?"), params).fetchone()


def _now() -> datetime:
    return datetime.now(timezone.utc).replace(tzinfo=None)


def get(key: str) -> DNAAnalysis | None:
    try:
        row = _execute(
            "SELECT dna_json, breakdown_json FROM creator_dna_cache "
            "WHERE cache_key = %s AND expires_at > %s", (key, _now().isoformat(" ")),
        )
        if row:
            dna = CreatorDNA.model_validate_json(row[0])
            # Pre-format cache entries need one fresh scan, even within their TTL.
            if "formats" not in dna.model_fields_set:
                return None
            return DNAAnalysis(dna=dna,
                               breakdown=Breakdown.model_validate_json(row[1]), cache_hit=True)
    except Exception as exc:
        # Unavailable storage or a stale schema must not disable the analyzer.
        logger.warning("DNA cache read failed (%s)", type(exc).__name__)
    return None


def put(key: str, result: DNAAnalysis) -> None:
    now = _now()
    try:
        _execute("""
            INSERT INTO creator_dna_cache (cache_key, dna_json, breakdown_json, created_at, expires_at)
            VALUES (%s, %s, %s, %s, %s)
            ON CONFLICT (cache_key) DO UPDATE SET
                dna_json = excluded.dna_json, breakdown_json = excluded.breakdown_json,
                created_at = excluded.created_at, expires_at = excluded.expires_at
            RETURNING cache_key
        """, (key, result.dna.model_dump_json(), result.breakdown.model_dump_json(),
              now.isoformat(" "), (now + TTL).isoformat(" ")))
    except Exception as exc:
        logger.warning("DNA cache write failed (%s)", type(exc).__name__)

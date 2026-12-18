import re

from .seed_data import SEEDS

if "." in __package__:
    from ..dna.store import connect
    from ..schemas import HumorStyle, ZeitgeistItem
else:
    from dna.store import connect
    from schemas import HumorStyle, ZeitgeistItem


def _seed(db):
    with db:
        db.executemany(
            "INSERT OR IGNORE INTO zeitgeist VALUES (?, ?)",
            [(item.item_id, item.model_dump_json()) for item in SEEDS],
        )


def initialize():
    db = connect()
    try:
        _seed(db)
    finally:
        db.close()


def _open_index():
    # Library callers can ingest or search without starting FastAPI first.
    db = connect()
    try:
        if not db.execute("SELECT 1 FROM zeitgeist LIMIT 1").fetchone():
            _seed(db)
        return db
    except Exception:
        db.close()
        raise


def ingest_zeitgeist_items(items: list[ZeitgeistItem]) -> int:
    db = _open_index()
    try:
        with db:
            db.executemany(
                "INSERT INTO zeitgeist VALUES (?, ?) ON CONFLICT(item_id) "
                "DO UPDATE SET body = excluded.body",
                [(item.item_id, item.model_dump_json()) for item in items],
            )
        return len(items)
    finally:
        db.close()


def _tokens(text):
    return set(re.findall(r"[^\W_]+", text.casefold()))


def search_zeitgeist(query: str, humor_style: HumorStyle | None = None,
                     avoid_tags: list[str] | None = None, limit: int = 5) -> list[ZeitgeistItem]:
    if limit <= 0:
        return []
    db = _open_index()
    try:
        items = [ZeitgeistItem.model_validate_json(row[0])
                 for row in db.execute("SELECT body FROM zeitgeist")]
    finally:
        db.close()

    blocked = {tag.strip().casefold() for tag in avoid_tags or [] if tag.strip()}
    terms = _tokens(query)
    ranked = []
    for item in items:
        tags = {tag.strip().casefold() for tag in item.tags}
        if blocked.intersection(tags | {item.item_id.casefold(), item.kind.value}):
            continue
        tag_words = _tokens(" ".join(tags))
        words = tag_words | _tokens(item.title) | _tokens(item.item_id)
        score = 2 * len(terms & words) + len(terms & tag_words)
        score += 1.25 * (humor_style in item.humor_styles) + max(0, min(1, item.freshness_score))
        ranked.append((-score, item.item_id, item))
    return [item for _, _, item in sorted(ranked)[:limit]]

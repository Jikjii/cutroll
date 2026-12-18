"""Editorial seed metadata. Ingest the same ID to attach a hosted asset."""

if "." in __package__:
    from ..schemas import ZeitgeistItem
else:
    from schemas import ZeitgeistItem


def item(key, kind, title, tags, styles, duration, freshness):
    return ZeitgeistItem(
        item_id=key, kind=kind, title=title, tags=tags.split(),
        humor_styles=styles.split(), duration_ms=duration, freshness_score=freshness,
        asset_url=f"cutroll://seed/{key}",
    )


SEEDS = [
    item("silent_stare", "reaction_gif", "Long stare into the lens",
         "awkward silence disbelief stare reaction pause", "dry_deadpan meme_heavy", 1450, .94),
    item("slow_blink", "reaction_gif", "One very slow blink",
         "confusion blink skeptical awkward reaction", "dry_deadpan", 1050, .83),
    item("empty_chair", "meme_clip", "Cut to an empty meeting room",
         "meeting office silence ghosted nobody work", "dry_deadpan founder_direct", 1800, .79),
    item("crickets", "sound_trope", "Crickets after the pitch",
         "silence pitch awkward failure pause crickets", "dry_deadpan", 1400, .72),
    item("narrator_cut", "template_trend", "Freeze frame and factual correction",
         "narrator freeze_frame correction irony expectation reality", "dry_deadpan", 2600, .91),
    item("whip_zoom", "meme_clip", "Whip zoom to the culprit",
         "reveal blame surprise zoom chaos betrayal", "chaotic_storytime", 950, .92),
    item("panic_tabs", "meme_clip", "Browser tabs multiply out of control",
         "work panic multitasking deadline overload chaos glitch", "chaotic_storytime meme_heavy", 1600, .96),
    item("double_take", "reaction_gif", "Wait, run that back",
         "shock surprise replay disbelief double_take reaction", "chaotic_storytime", 1150, .89),
    item("record_stop", "sound_trope", "Record scratch before the plot twist",
         "scratch interruption surprise reversal twist rewind", "chaotic_storytime meme_heavy", 680, .81),
    item("rewind_open", "template_trend", "Cold open on disaster then rewind",
         "storytime chaos disaster rewind hook flashback", "chaotic_storytime", 3200, .97),
    item("tiny_win", "reaction_gif", "Restrained fist pump at the desk",
         "success launch first_sale win office celebration", "founder_direct", 1200, .88),
    item("zero_sales", "meme_clip", "Refreshing a flat sales dashboard",
         "startup revenue sales launch dashboard failure refresh", "founder_direct dry_deadpan", 2100, .93),
    item("payment_ping", "sound_trope", "New order notification",
         "sales revenue payment success ping chime order", "founder_direct none", 520, .9),
    item("build_receipts", "template_trend", "Show the build beside the numbers",
         "startup proof revenue metrics demo split_screen growth", "founder_direct", 3600, .98),
    item("runway", "template_trend", "Cash runway countdown",
         "startup budget funding burn cash countdown finance", "founder_direct", 2800, .86),
    item("espresso", "meme_clip", "Perfect pour before the inbox opens",
         "coffee morning ritual espresso calm desk work", "luxury_minimal dry_deadpan", 1900, .84),
    item("glass_glint", "reaction_gif", "A quiet toast in golden light",
         "toast win celebration glass light elegant", "luxury_minimal", 1250, .87),
    item("page_turn", "sound_trope", "Thick paper page turn",
         "paper tactile editorial book soft transition", "luxury_minimal none", 740, .82),
    item("texture_match", "template_trend", "Linen to stone texture match",
         "texture design neutral interior match_cut calm detail", "luxury_minimal", 2400, .95),
    item("soft_focus", "template_trend", "Slow focus pull to product detail",
         "beauty product macro soft reveal focus editorial", "luxury_minimal none", 2700, .9),
    item("loading_face", "reaction_gif", "Buffering mid-thought",
         "confusion loading buffering brain lag reaction glitch", "meme_heavy dry_deadpan", 1300, .95),
    item("confetti_fail", "meme_clip", "Confetti cannon fires too early",
         "failure celebration premature chaos confetti fail", "meme_heavy chaotic_storytime", 1550, .84),
    item("dramatic_boom", "sound_trope", "Bass drop on a tiny inconvenience",
         "vine_boom bass shock dramatic impact reveal loud", "meme_heavy", 880, .91),
    item("boss_health", "template_trend", "Final boss health bar appears",
         "gaming challenge boss escalation battle progress", "meme_heavy", 2100, .92),
    item("keyboard_smash", "meme_clip", "Furious typing with no progress",
         "coding deadline panic keyboard work frustration", "meme_heavy chaotic_storytime", 1650, .88),
    item("field_notes", "template_trend", "Date stamped field journal",
         "travel documentary diary location timestamp photo", "none", 3000, .85),
    item("shutter", "sound_trope", "Single camera shutter",
         "camera_shutter camera photo snapshot transition travel", "none luxury_minimal", 390, .94),
    item("nod", "reaction_gif", "Small nod of recognition",
         "agreement listening approval nod reaction interview", "none founder_direct", 970, .8),
    item("timeline", "template_trend", "Milestones along a timeline",
         "progress timeline milestones history education dates", "none", 3500, .89),
    item("marker", "sound_trope", "Marker underlines the key word",
         "underline marker education writing proof highlight", "none founder_direct", 610, .78),
]

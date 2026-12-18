"""Source-clock retention cues and scoring on the final, fulfilled edit."""

from dataclasses import dataclass
from statistics import median

from api.schemas import BeatSource, CameraMotion, EDLBeat, EDLClause, WordToken
from .models import CreatorDNA, RetentionReport, RetentionSignals

WINDOW = 250


@dataclass
class Cues:
    dead_zones: list[tuple[int, int]]
    peak_words: list[int]


def detect(signals: RetentionSignals | None, words: list[WordToken], dna: CreatorDNA) -> Cues:
    if not signals or not signals.energy_windows:
        return Cues([], [])
    energy = signals.energy_windows
    zones = []
    # Split static video at significant changes in level. A loud syllable
    # should not hide a monotonous stretch elsewhere in the same shot.
    for span in signals.visual_dead_zones:
        start = (span.start_ms + WINDOW - 1) // WINDOW
        stop = min(len(energy), span.end_ms // WINDOW)
        if start >= stop:
            continue
        low = high = energy[start]
        for i in range(start + 1, stop + 1):
            if i < stop:
                low, high = min(low, energy[i]), max(high, energy[i])
                if high - low <= max(0.006, high * 0.28):
                    continue
            if (i - start) * WINDOW > 2000:
                zones.append((start * WINDOW, i * WINDOW))
            if i < stop:
                start = i
                low = high = energy[i]

    peaks = []
    # Increase sensitivity and shorten the refractory period for commentary.
    frequency = dna.zoom_frequency
    for i, level in enumerate(energy):
        if not frequency or level < 0.02 or len(energy) < 3:
            continue
        nearby = energy[max(0, i - 4):i] + energy[i + 1:i + 5]
        if level <= max(nearby) or level < median(nearby) * (2.5 - frequency):
            continue
        at = i * WINDOW
        spoken = [w for w in words if w.startMs < at + WINDOW and w.endMs > at]
        if spoken:
            word = max(spoken, key=lambda w: min(w.endMs, at + WINDOW) - max(w.startMs, at))
            if not peaks or word.startMs - peaks[-1] >= 2400 - 1800 * frequency:
                peaks.append(word.startMs)
    return Cues(zones, peaks)


def finish(beats: list[EDLBeat], clauses: list[EDLClause], words: list[WordToken],
           cues: Cues, dna: CreatorDNA) -> tuple[RetentionReport, int]:
    last = beats[-1]
    spoken_end = max(w.endMs for w in words if w.startMs < last.end_ms and w.endMs > last.start_ms)
    if dna.seamless_loop:
        last.end_ms = spoken_end
        clauses[-1].endMs = last.end_ms
    for beat in beats:
        if beat.source == BeatSource.talking_head and any(
            beat.start_ms <= t < beat.end_ms for t in cues.peak_words
        ):
            beat.motion = CameraMotion.punch_in

    fixed = total = 0
    for start, end in cues.dead_zones:
        kept = [b for b in beats if b.start_ms < end and b.end_ms > start]
        if not kept:
            continue  # Entirely removed retake or silence.
        total += 1
        if any(b.source in (BeatSource.camera_roll, BeatSource.meme_clip)
               or b.motion == CameraMotion.punch_in for b in kept):
            fixed += 1
        else:
            heads = [b for b in kept if b.source == BeatSource.talking_head]
            if heads:
                closest = min(heads, key=lambda b: abs(b.start_ms - (start + end) / 2))
                closest.motion = CameraMotion.punch_in
                fixed += 1

    latency = max(0, words[0].startMs)
    tail = max(0, last.end_ms - spoken_end)
    cadence = sum(c.endMs - c.startMs for c in clauses) / (1000 * len(beats))
    warnings = []
    if latency > 500:
        warnings.append(f"Weak opening: {latency} ms of dead air before speech in the original take.")
    if fixed < total:
        warnings.append(f"{total - fixed} static stretches remain.")
    # Editorial heuristic, not a calibrated watch-through probability.
    score = (100 - min(30, latency / 40) - min(25, abs(cadence - dna.target_cut_cadence_sec) * 10)
             - 30 * (total - fixed) / max(1, total) - min(15, tail / 20))
    return RetentionReport(
        hook_latency_ms=latency, dead_zones_fixed=fixed, avg_cut_cadence_sec=round(cadence, 3),
        loop_tightness_ms=tail, predicted_hold_score=round(score), warnings=warnings,
    ), 40 if dna.seamless_loop else 0

"""Правки отдельных реплик и временные образцы голосов из уже проверенных встреч."""

from __future__ import annotations

import json
import math
import re
from bisect import bisect_left
from collections import Counter, defaultdict
from copy import copy
from dataclasses import dataclass, replace
from datetime import datetime
from itertools import accumulate
from pathlib import Path
from zipfile import BadZipFile

from .config import Config
from .session import EMBEDDINGS_FILE, Meta, State, load_embeddings
from .voices import MAX_SAMPLES, VoiceLibrary, VoiceProfile, centroid_of, unit


@dataclass(frozen=True)
class Answer:
    name: str | None
    rejected: str | None
    mixed: bool = False
    overlaps_mix: bool = False

    def conflicts(self, speaker: str) -> bool:
        if self.name:
            return self.name != speaker
        return not self.rejected or self.rejected == speaker


# Неоднозначную правку не показываем, но брать такой кластер для обучения тоже нельзя.
_CONTESTED = Answer(None, None)
_MIXED = Answer(None, None, mixed=True, overlaps_mix=True)
_OVERLAP = Answer(None, None, overlaps_mix=True)
MIXED_LABEL = "Несколько голосов"
UNCERTAIN_LABEL = "Голос не определён"
Blocked = dict[str, list[list[float]]]


def _name(value) -> str | None:
    if not isinstance(value, str):
        return None
    value = value.strip()
    if not value or not value.isprintable() or value in ("Me", MIXED_LABEL, UNCERTAIN_LABEL) or re.fullmatch(r"Speaker\s+\d+", value):
        return None
    return value


def _interval(start, end) -> bool:
    return all(type(t) in (int, float) and math.isfinite(t) for t in (start, end)) and 0 <= start < end


def _read(path: Path):
    if path.is_symlink() or not path.is_file():
        return None
    return json.loads(path.read_text(encoding="utf-8"))


def _public_meta(directory: Path) -> Meta | None:
    if directory.is_symlink() or not directory.is_dir():
        return None
    data = _read(directory / "meta.json")
    if isinstance(data, dict) and data.get("id") == directory.name and data.get("private", False) is False:
        return Meta.from_dict(data)
    return None


def _answers(directory: Path, meta: Meta, before: datetime | None = None) -> dict:
    rows = _read(directory / "voice-review.json")
    if not isinstance(rows, list):
        return {}
    answers = {}
    for row in rows:
        if not isinstance(row, dict) or row.get("session") != meta.id:
            continue
        interval = row.get("start"), row.get("end")
        hint = row.get("emb")
        if type(hint) is not int or hint < 0 or not _interval(*interval):
            continue
        if "reviewed_at" in row:
            try:
                reviewed = datetime.fromisoformat(row["reviewed_at"])
                if reviewed < meta.started_at or (before and reviewed >= before):
                    continue
            except (TypeError, ValueError):
                continue
        name, suggested = _name(row.get("name")), _name(row.get("suggested"))
        verdict = row.get("verdict")
        if verdict == "mixed" and row.get("name") is None:
            answers[interval] = _MIXED
            continue
        if answers.get(interval) == _MIXED:
            continue
        if verdict == "wrong" and suggested and row.get("name") is None:
            answer = Answer(None, suggested)
        elif name and (verdict == "named" or (verdict == "correct" and name == suggested)):
            answer = Answer(name, None)
        else:
            continue
        answers[interval] = _CONTESTED if interval in answers else answer
    return answers


def _match(st: State, answers: dict) -> dict[int, Answer]:
    # При повторном распознавании индексы меняются. Ищем ровно одну реплику того же интервала.
    if not answers or not isinstance(st.speaker_of_emb, list) or not isinstance(st.embeddings, list):
        return {}
    records = [r for r in st.records if r.channel == "sys" and _interval(r.start, r.end)]
    counts = Counter((r.start, r.end) for r in records)
    indices = Counter(r.emb for r in records if type(r.emb) is int)
    mixed = [interval for interval, answer in answers.items() if answer.mixed]
    matches = {}
    for r in records:
        interval = (r.start, r.end)
        if type(r.emb) is not int or not 0 <= r.emb < min(len(st.speaker_of_emb), len(st.embeddings)):
            continue
        if type(st.speaker_of_emb[r.emb]) is not int or st.speaker_of_emb[r.emb] < 0:
            continue
        unique = counts[interval] == 1 and indices[r.emb] == 1
        # При новых границах не переносим подпись на соседей, но общие с отмеченным
        # звуком отрезки (даже частичные) тоже нельзя брать в образцы.
        if any(r.start < end and start < r.end for start, end in mixed):
            matches[r.emb] = _MIXED if unique and interval in mixed else _OVERLAP
        elif interval in answers and r.emb not in matches:
            matches[r.emb] = answers[interval] if unique else _CONTESTED
    return matches


def uncertain_indices(st: State) -> set[int]:
    """Неразделённая речь исключает образцы на всей пересекающейся дорожке sys.

    У короткой перебивки может не быть собственного отпечатка. Сравниваем
    полуоткрытые интервалы, граница без общего звука безопасна.
    """
    unsafe = [r for r in st.records if r.channel == "sys" and r.voice_uncertain]
    if not unsafe:
        return set()
    excluded = {r.emb for r in unsafe if type(r.emb) is int and r.emb >= 0}
    spans = sorted((r.start, r.end) for r in unsafe if _interval(r.start, r.end))
    starts = [start for start, _ in spans]
    # Для всех отрезков, начавшихся до конца реплики, нужен только самый поздний конец.
    ends = list(accumulate((end for _, end in spans), max))
    for r in st.records:
        if r.channel != "sys" or type(r.emb) is not int or r.emb < 0 or not _interval(r.start, r.end):
            continue
        n = bisect_left(starts, r.end)
        if n and ends[n - 1] > r.start:
            excluded.add(r.emb)
    return excluded


def mixed_indices(directory: Path, st: State) -> set[int]:
    """Отдельная команда learn тоже обязана исключить смешанные реплики."""
    meta = _public_meta(directory)
    if not meta:
        raise ValueError("Недоступны сведения о записи")
    matches = _match(st, _answers(directory, meta))
    return {i for i, answer in matches.items() if answer.overlaps_mix}


def _block(blocked: Blocked, session_id: str, st: State, matches: dict[int, Answer]) -> set[int]:
    excluded = uncertain_indices(st) | {i for i, answer in matches.items() if answer.overlaps_mix}
    for i in excluded:
        if i < len(st.embeddings):
            vector = unit(st.embeddings[i])
            if vector is not None:
                blocked.setdefault(session_id, []).append(list(vector))
    return excluded


def without_mixed(lib: VoiceLibrary, blocked: Blocked) -> VoiceLibrary:
    """Образец мог попасть в библиотеку до ответа. Для сопоставления убираем
    только совпавшие источник и нормированный вектор. На диске ничего не меняем.
    """
    if not blocked:
        return lib

    def excluded(sample):
        session_id, sep, suffix = (sample.src or "").partition(":")
        if not sep or suffix == "mic":
            return False
        # В npz исходный вектор округлён до float32, в профиле нормирован до округления.
        return any(len(sample.v) == len(v) and all(math.isclose(x, y, rel_tol=2 ** -22)
                                                   for x, y in zip(sample.v, v))
                   for v in blocked.get(session_id, ()))

    lib.names()
    filtered = copy(lib)
    filtered.profiles = {}
    for name, profile in lib.profiles.items():
        keep = [s for s in profile.samples if not excluded(s)]
        removed = len(profile.samples) - len(keep)
        if not removed:
            filtered.profiles[name] = profile
        elif keep and (c := centroid_of([s.v for s in keep])):
            filtered.profiles[name] = replace(profile, count=max(0, profile.count - removed),
                                              samples=keep, centroid=c)
    return filtered


def _samples(directory: Path, current: Meta, dim: int, min_embed_s: float,
             blocked: Blocked) -> dict[tuple[str, str], list[float]]:
    review = directory / "voice-review.json"
    if directory.name == current.id or directory.is_symlink() or review.is_symlink() or not review.is_file():
        return {}
    meta = _public_meta(directory)
    if not meta or meta.started_at >= current.started_at:
        return {}
    answers = _answers(directory, meta, current.started_at)
    if not any(answer.name or answer.mixed for answer in answers.values()):
        return {}
    data = _read(directory / "state.json")
    if not isinstance(data, dict) or data.get("status") != "finalized":
        return {}
    st = State.from_dict(data)
    # continuation.py назначает всем частям встречи общий путь. Сам файл не открываем.
    if (st.continues or st.continued_by) and not st.raw_path:
        return {}
    meeting = st.raw_path or meta.id
    if not st.embeddings and not st.mic_embeddings:
        path = directory / EMBEDDINGS_FILE
        if path.is_symlink() or not path.is_file():
            return {}
        st.embeddings, _ = load_embeddings(path)
    matches = _match(st, answers)
    unsafe = _block(blocked, meta.id, st, matches)
    samples = defaultdict(list)
    for r in st.records:
        if r.channel != "sys" or type(r.emb) is not int or r.emb not in matches or r.emb in unsafe:
            continue
        name = matches[r.emb].name
        vector = st.embeddings[r.emb]
        if (name and r.end - r.start >= min_embed_s and isinstance(vector, list) and len(vector) == dim
                and all(type(x) in (float, int) and math.isfinite(x) for x in vector)):
            samples[name].append(vector)
    # У каждой встречи по одному голосу за имя, сколько бы отрывков ни проверили.
    return {(meeting, name): c for name, vectors in samples.items() if (c := centroid_of(vectors))}


_INVALID = (OSError, ValueError, TypeError, KeyError, AttributeError, OverflowError, RecursionError,
            IndexError, BadZipFile, EOFError)


def reviewed_voices(cfg: Config, session_id: str, st: State,
                    lib: VoiceLibrary) -> tuple[dict[int, Answer], VoiceLibrary, Blocked]:
    blocked: Blocked = {}
    root = cfg.sessions_dir
    if not session_id or Path(session_id).name != session_id or session_id == "..":
        return {}, lib, blocked
    try:
        if root.is_symlink():
            return {}, lib, blocked
        current = _public_meta(root / session_id)
        if not current:
            return {}, lib, blocked
        directories = list(root.iterdir())
    except _INVALID:
        return {}, lib, blocked
    try:
        answers = _match(st, _answers(root / session_id, current))
        _block(blocked, session_id, st, answers)
    except _INVALID:
        answers = {}

    dim = len(st.embeddings[0]) if st.embeddings else 0
    parts = defaultdict(list)
    for directory in directories:
        try:
            for key, v in _samples(directory, current, dim, cfg.min_embed_s, blocked).items():
                if key[0] != st.raw_path:
                    parts[key].append(v)
        except _INVALID:
            continue
    samples = defaultdict(list)
    for (_, name), vectors in parts.items():
        if c := centroid_of(vectors):
            samples[name].append(c)
    lib = without_mixed(lib, blocked)
    profiles = {}
    for name, vectors in samples.items():
        if len(vectors) < cfg.voice_min_samples or not (c := centroid_of(vectors)):
            continue
        # Не заменяем устойчивый профиль тёзкой. Согласованные образцы учитываем
        # вместе с уже накопленными, без записи новых отпечатков в библиотеку.
        stored = lib.get(name)
        if stored is not None and len(stored.centroid) == len(c):
            previous = unit(stored.centroid)
            if previous is not None:
                if float(previous @ c) < cfg.voice_match_similarity:
                    continue
                weight = min(MAX_SAMPLES, max(1, stored.count))
                c = centroid_of([stored.centroid] * weight + vectors) or stored.centroid
        profiles[name] = VoiceProfile(name, len(vectors), c)
    if not profiles:
        return answers, lib, blocked
    combined = copy(lib)
    combined.profiles = {**lib.profiles, **profiles}
    return answers, combined, blocked

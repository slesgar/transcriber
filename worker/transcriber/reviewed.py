"""Правки отдельных реплик и временные образцы голосов из уже проверенных встреч."""

from __future__ import annotations

import json
import math
import re
from collections import Counter, defaultdict
from copy import copy
from dataclasses import dataclass
from datetime import datetime
from pathlib import Path
from zipfile import BadZipFile

from .config import Config
from .session import EMBEDDINGS_FILE, Meta, State, load_embeddings
from .voices import MAX_SAMPLES, VoiceLibrary, VoiceProfile, centroid_of, unit


@dataclass(frozen=True)
class Answer:
    name: str | None
    rejected: str | None

    def conflicts(self, speaker: str) -> bool:
        if self.name:
            return self.name != speaker
        return not self.rejected or self.rejected == speaker


# Неоднозначную правку не показываем, но брать такой кластер для обучения тоже нельзя.
_CONTESTED = Answer(None, None)


def _name(value) -> str | None:
    if not isinstance(value, str):
        return None
    value = value.strip()
    if not value or not value.isprintable() or value == "Me" or re.fullmatch(r"Speaker\s+\d+", value):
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
    matches = {}
    for r in records:
        interval = (r.start, r.end)
        if interval not in answers or type(r.emb) is not int or not 0 <= r.emb < min(len(st.speaker_of_emb), len(st.embeddings)):
            continue
        if type(st.speaker_of_emb[r.emb]) is not int or st.speaker_of_emb[r.emb] < 0:
            continue
        unique = counts[interval] == 1 and indices[r.emb] == 1
        matches[r.emb] = answers[interval] if unique else _CONTESTED
    return matches


def _samples(directory: Path, current: Meta, dim: int, min_embed_s: float) -> dict[tuple[str, str], list[float]]:
    review = directory / "voice-review.json"
    if directory.name == current.id or directory.is_symlink() or review.is_symlink() or not review.is_file():
        return {}
    meta = _public_meta(directory)
    if not meta or meta.started_at >= current.started_at:
        return {}
    answers = _answers(directory, meta, current.started_at)
    if not any(answer.name for answer in answers.values()):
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
    samples = defaultdict(list)
    for r in st.records:
        if r.channel != "sys" or type(r.emb) is not int or r.emb not in matches:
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


def reviewed_voices(cfg: Config, session_id: str, st: State, lib: VoiceLibrary) -> tuple[dict[int, Answer], VoiceLibrary]:
    root = cfg.sessions_dir
    if not st.embeddings or not session_id or Path(session_id).name != session_id or session_id == "..":
        return {}, lib
    try:
        if root.is_symlink():
            return {}, lib
        current = _public_meta(root / session_id)
        if not current:
            return {}, lib
        directories = list(root.iterdir())
    except _INVALID:
        return {}, lib
    try:
        answers = _match(st, _answers(root / session_id, current))
    except _INVALID:
        answers = {}

    parts = defaultdict(list)
    for directory in directories:
        try:
            for key, v in _samples(directory, current, len(st.embeddings[0]), cfg.min_embed_s).items():
                if key[0] != st.raw_path:
                    parts[key].append(v)
        except _INVALID:
            continue
    samples = defaultdict(list)
    for (_, name), vectors in parts.items():
        if c := centroid_of(vectors):
            samples[name].append(c)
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
        return answers, lib
    combined = copy(lib)
    combined.profiles = {**lib.profiles, **profiles}
    return answers, combined

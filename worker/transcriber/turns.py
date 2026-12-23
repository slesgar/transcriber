"""Границы слов в склейке, активность плиток в исходной записи, проверка смены голоса."""
from __future__ import annotations

from dataclasses import dataclass
from typing import Callable

import numpy as np

from .asr import Segment, Word
from .blocks import Block
from .config import Config
from .talk import Span, is_bot
from .voices import MARGIN, unit


@dataclass(frozen=True)
class Turn:
    segment: Segment
    uncertain: bool = False
    changed: bool = False


def _part(seg: Segment, start: int, stop: int) -> Segment:
    words = seg.words
    left = words[start].offset if start else 0
    right = words[stop].offset if stop < len(words) else len(seg.text)
    return Segment(words[start].start if start else seg.start,
                   words[stop-1].end if stop < len(words) else seg.end,
                   seg.text[left:right].rstrip(),
                   tuple(Word(w.start, w.end, w.offset-left) for w in words[start:stop]))


def _activity(spans: list[Span], start: float, end: float, cfg: Config) -> list[Span]:
    return [(max(start, a), min(end, b), name) for a, b, name in spans
            if a < end and b > start and not is_bot(name, cfg.talk_bot_patterns)]


def _overlaps(spans: list[Span]) -> list[tuple[float, float]]:
    # all_active_spans выдаёт интервалы одной выборки вместе, по времени.
    result = []
    for i, (start, end, name) in enumerate(spans):
        for j in range(i+1, len(spans)):
            a, b, other = spans[j]
            if a >= end:
                break
            if name != other:
                result.append((max(start, a), min(end, b)))
    return result


def simultaneous(spans: list[Span], start: float, end: float, cfg: Config) -> bool:
    return bool(_overlaps(_activity(spans, start, end, cfg)))


def _changes(cfg: Config, block: Block, seg: Segment, embed: Callable, spans: list[Span]) -> list[Turn]:
    """Ищем смену на соседних окнах. Для разреза проверяем обе половины каждого окна."""
    # Окна короче секунды нестабильны даже для локальной проверки края.
    width = max(2.0, cfg.min_embed_s)
    rate = cfg.sample_rate
    end = min(len(block.audio)/rate, seg.end)
    threshold = cfg.speaker_similarity
    if end-seg.start < width:
        return [Turn(seg)]
    cache = {}

    def vector(a, b):
        key = (round(a*rate), round(b*rate))
        if key not in cache:
            audio = block.audio[key[0]:key[1]]
            cache[key] = unit(embed(audio)) if audio.size and np.any(audio) else None
        return cache[key]

    def similarity(a, b):
        return float(a @ b) if a is not None and b is not None else None

    half = width/2

    def edge_change(start, stop):
        # Короткая перебивка на краю теряется в среднем отпечатке. Проверяем
        # край по двум соседним окнам, не присваивая ему имя по одной секунде.
        if stop-start < 3*half:
            return False
        for origin, step in ((start, half), (stop, -half)):
            def window(i):
                return vector(*sorted((origin+i*step, origin+(i+1)*step)))
            edge, inner = window(0), window(1)
            if edge is None or inner is None:
                return True
            if edge @ inner < threshold:
                other = window(2)
                if other is None or (edge @ other < threshold and inner @ other >= threshold):
                    return True
        return False

    # Короткие куски не делим. Половины годятся только для отбраковки,
    # в библиотеку и в кластеризацию эти короткие векторы никогда не попадают.
    if end-seg.start < 2*width:
        mid = (seg.start+end)/2
        score = similarity(vector(seg.start, mid), vector(mid, end))
        return [Turn(seg, uncertain=score is None or score < threshold or edge_change(seg.start, end))]

    # Шаг в пол-окна. Последнюю пару проверяем и при неполном шаге.
    probes = list(np.arange(seg.start+width, end-width, half)) + [end-width]
    suspect = []
    invalid = False
    borderline = []
    for t in probes:
        score = similarity(vector(t-width, t), vector(t, t+width))
        if score is None:
            invalid = True
        elif score < threshold:
            suspect.append(t)
        elif score < cfg.voice_match_similarity:
            # Два похожих голоса: доказательств для разреза мало. Отбрасываем
            # пример, если по обе стороны голос устойчивее, чем на стыке.
            l = vector(t-width, t-half)
            a = vector(t-half, t)
            b = vector(t, t+half)
            r = vector(t+half, t+width)
            if any(v is None for v in (l, a, b, r)) or min(l @ a, b @ r) - a @ b > MARGIN:
                borderline.append(t)
    if not suspect:
        return [Turn(seg, uncertain=invalid or bool(borderline) or edge_change(seg.start, end))]
    if len(seg.words) < 2:
        return [Turn(seg, uncertain=True)]

    candidates = []
    for i in range(1, len(seg.words)):
        a, b = seg.words[i-1].end, seg.words[i].start
        if a-seg.start < width or end-b < width or b < a:
            continue
        mid = (a+b)/2
        if not any(abs(mid-t) <= half for t in suspect):
            continue
        across = similarity(vector(a-width, a), vector(b, b+width))
        if across is None or across >= threshold:
            continue
        # Для проверки устойчивости берём до двух окон с каждой стороны.
        # Интервалы не пересекаются и не захватывают слова за границей.
        # Короткую смену на краю по-прежнему проверяет edge_change.
        span = min(width, (a - seg.start) / 2, (end - b) / 2)
        if span < 1.5 * half:
            span = half
        # Соседняя смена может попасть в длинное окно (А–Б–А).
        # В таком случае оставляем возможность подтвердить короткую реплику.
        nearby = any(width <= abs(t-mid) <= 2*span for t in suspect)
        lengths = (span, half) if span > half and nearby else (span,)
        for size in lengths:
            left, near_left = vector(a-2*size, a-size), vector(a-size, a)
            near_right, right = vector(b, b+size), vector(b+size, b+2*size)
            if any(v is None for v in (left, near_left, near_right, right)):
                continue
            within = min(float(left @ near_left), float(near_right @ right))
            edge = float(near_left @ near_right)
            if within >= threshold and edge < threshold:
                break
        else:
            continue
        # Пауза и смена подсветки уточняют только акустически подтверждённый разрез.
        x, y = block.map_to_original(a), block.map_to_original(b)
        before = {n for u, v, n in spans if u < x <= v}
        after = {n for u, v, n in spans if u <= y < v}
        tile = bool(before and after and before.isdisjoint(after))
        score = within - max(across, edge) + min((b-a)/width, 1) + threshold*tile
        # При равных оценках уточняем стык по ближайшим к нему словам.
        local = similarity(vector(a-half, a), vector(b, b+half))
        candidates.append((score, -local if local is not None else -1., i))

    chosen = []
    for _, _, i in sorted(candidates, reverse=True):
        # Даже между двумя разрезами должно хватать звука на отдельный отпечаток.
        if all(seg.words[max(i, j)-1].end - seg.words[min(i, j)].start >= width for j in chosen):
            chosen.append(i)
    if not chosen:
        return [Turn(seg, uncertain=True)]
    cuts = [0, *sorted(chosen), len(seg.words)]
    parts = []
    for start, stop in zip(cuts, cuts[1:]):
        part = _part(seg, start, stop)
        uncertain = any(part.start+width <= t <= part.end-width for t in suspect + borderline)
        parts.append(Turn(part, uncertain=uncertain or invalid or edge_change(part.start, min(end, part.end)),
                          changed=start > 0))
    return parts


def turns(cfg: Config, block: Block, segment: Segment, embed: Callable, activity: list[Span]) -> list[Turn]:
    """Не разделяем слова, звучащие одновременно. Остальные интервалы проверяем независимо."""
    spans = _activity(activity, block.map_to_original(segment.start),
                      block.map_to_original(segment.end), cfg)
    overlap = _overlaps(spans)
    if not overlap:
        return _changes(cfg, block, segment, embed, spans)
    if not segment.words:
        return [Turn(segment, uncertain=True)]
    dirty = [any(block.map_to_original(w.start) < b and block.map_to_original(w.end) > a
                 for a, b in overlap) for w in segment.words]
    edges = [0] + [i for i in range(1, len(dirty)) if dirty[i] != dirty[i-1]] + [len(dirty)]
    out = []
    for i, j in zip(edges, edges[1:]):
        part = _part(segment, i, j)
        if dirty[i]:
            out.append(Turn(part, uncertain=True))
        else:
            out.extend(_changes(cfg, block, part, embed, spans))
    return out

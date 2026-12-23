from __future__ import annotations

import logging
import math
import re
from dataclasses import dataclass
from numbers import Real

import numpy as np

PROMPT_MAX = 600  # chars; whisper keeps ~224 tokens of prompt
# чем длиннее промпт, тем охотнее модель пересказывает его вместо речи; 12 терминов + ~20 фамилий
# (тикет 09) плюс ~15 названий систем и проектов (судья 14.10: главная потеря смысла — искажённые термины)
# умещаются в PROMPT_MAX; утечки ловит quality.prompt_leak (от трёх слов подсказки подряд)
GLOSSARY_MAX = 48
NO_SPEECH_MAX = 0.6     # сегмент с такой вероятностью тишины — не речь, а домысел модели
LOGPROB_MIN = -1.2      # и сегмент, в который модель сама не верит


def clean_text(text: str, hallucinations: list[str]) -> str:
    out = text
    for h in hallucinations:
        out = re.sub(re.escape(h) + r"[\s.…!,;:—-]*", "", out, flags=re.IGNORECASE)
    out = re.sub(r"\s*[,;:]\s*(?=[,;:.]|$)", "", out)
    return re.sub(r"\s+", " ", out).strip()


def build_prompt(participants: list[str], glossary: list[str], include_participants: bool = False,
                 owner: str = "Owner") -> str:
    """Короткий промпт из терминов, без ярлыков: заголовки вроде «Термины:» whisper принимает за начало
    реплики и продолжает их («Термины. Термины…», «Термина, Слава, …»). Имена — только когда
    участники действительно известны."""
    parts = []
    if include_participants and participants:
        names = [owner] + [p for p in participants if p and p != owner]
        parts.append(f"{', '.join(names)}.")
    if glossary:
        parts.append(f"{', '.join(glossary[:GLOSSARY_MAX])}.")
    prompt = " ".join(parts)
    return prompt if len(prompt) <= PROMPT_MAX else prompt[:PROMPT_MAX - 1].rsplit(",", 1)[0] + "."


@dataclass(frozen=True)
class Word:
    """Секунды внутри склейки и позиция первого символа в очищенном Segment.text."""
    start: float
    end: float
    offset: int


@dataclass
class Segment:
    """Кусок блока, как его нарезал whisper. Секунды — от начала блока, не от начала встречи."""
    start: float
    end: float
    text: str
    words: tuple[Word, ...] = ()


def _seconds(value: Real) -> float:
    # MLX округляет до сотых. Прямой float(np.float32(1.1)) даёт 1.1000000238
    # и выносит слово за границу того же времени, пришедшего в обычном float.
    return float(str(value)) if isinstance(value, np.float32) else float(value)


def _aligned_words(segment: Segment, entries: object) -> tuple[Word, ...]:
    """Только последовательное точное совпадение. После вырезания текста разрезы небезопасны."""
    if not isinstance(entries, list) or not 0 <= segment.start < segment.end < math.inf:
        return ()
    text, cursor, previous = segment.text, 0, segment.start
    words: list[Word] = []
    for entry in entries:
        if not isinstance(entry, dict) or not isinstance(entry.get("word"), str):
            return ()
        start, end = entry.get("start"), entry.get("end")
        if not all(isinstance(t, Real) and not isinstance(t, bool) for t in (start, end)):
            return ()
        start, end = _seconds(start), _seconds(end)
        if not previous <= start <= end <= segment.end:
            return ()
        previous = end
        token = " ".join(entry["word"].split())
        if not token:
            continue
        if text.startswith(" ", cursor):
            cursor += 1
        if not text.startswith(token, cursor):
            return ()
        # MLX может вернуть дефис, пунктуацию или продолжение слова отдельно.
        # Границу внутри слова не добавляем. Знаку без звука отдельное время не нужно.
        lexical = any(ch.isalnum() for ch in token)
        if lexical and start == end:
            return ()
        if words and (not lexical or text[cursor - 1] != " "):
            last = words[-1]
            words[-1] = Word(last.start, end, last.offset)
        elif lexical:
            words.append(Word(start, end, cursor))
        cursor += len(token)
    return tuple(words) if cursor == len(text) else ()


def kept_segments(result: dict) -> list[dict]:
    """Сегменты без тех, которым сама модель не верит."""
    return [s for s in (result.get("segments") or [])
            if float(s.get("no_speech_prob", 0.0) or 0.0) <= NO_SPEECH_MAX
            and float(s.get("avg_logprob", 0.0) or 0.0) >= LOGPROB_MIN]


class Transcriber:
    def __init__(self, model_name: str, language: str, hallucinations: list[str], sample_rate: int = 16000,
                 cache_mb: int | None = None):
        import mlx_whisper

        self.mlx_whisper = mlx_whisper
        self.model_name = model_name
        self.language = language
        self.hallucinations = hallucinations
        self.sample_rate = sample_rate
        self.mx = None
        if cache_mb is not None:
            # MLX не отдаёт системе освобождённые Metal-буферы, а складывает их в кеш «на потом»; потолок
            # кеша по умолчанию — почти вся память машины. Блоки разной длины буферы не переиспользуют,
            # и за сутки воркер вырастал до 14 ГБ. Сверх лимита кеш сбрасывается при следующем выделении.
            import mlx.core as mx

            self.mx = mx
            mx.set_cache_limit(cache_mb * 2 ** 20)

    def release(self) -> None:
        """Между встречами: кеш буферов отдаём системе, в памяти остаются только веса модели."""
        if self.mx is not None:
            self.mx.clear_cache()

    def __call__(self, audio: np.ndarray, prompt: str = "") -> list[Segment]:
        """Блок на 45-90 с → сегменты с временами внутри блока.

        ``condition_on_previous_text`` включён: внутри блока это тот самый контекст,
        ради которого реплики и склеиваются, а утечка предыдущего текста ограничена блоком.
        """
        return self._run(audio, prompt, timed=False)

    def timed(self, audio: np.ndarray, prompt: str = "") -> list[Segment]:
        """Запросить границы слов, сохранив обычное распознавание при сбое выравнивания."""
        try:
            return self._run(audio, prompt, timed=True)
        except Exception as exc:
            logging.getLogger("transcriber").warning("Whisper: сбой разметки слов (%s), повтор без неё",
                                                     type(exc).__name__)
            return self(audio, prompt)

    def _run(self, audio: np.ndarray, prompt: str, *, timed: bool) -> list[Segment]:
        result = self.mlx_whisper.transcribe(
            np.ascontiguousarray(audio, dtype=np.float32),
            path_or_hf_repo=self.model_name,
            language=self.language,
            initial_prompt=prompt or None,
            fp16=True,
            condition_on_previous_text=True,
            **({"word_timestamps": True} if timed else {}),
        )
        segments = kept_segments(result)
        if not (result.get("segments") or []):
            text = clean_text(result.get("text", ""), self.hallucinations)
            return [Segment(0.0, len(audio) / self.sample_rate, text)] if text else []
        out = []
        for s in segments:
            text = clean_text(s.get("text", ""), self.hallucinations)
            if text:
                seconds = _seconds if timed else float
                segment = Segment(seconds(s.get("start") or 0.), seconds(s.get("end") or 0.), text)
                if timed:
                    segment.words = _aligned_words(segment, s.get("words"))
                out.append(segment)
        return out

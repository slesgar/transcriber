from transcriber.asr import Segment, build_prompt, clean_text


def test_clean_strips_hallucinations_and_space():
    h = ["Продолжение следует", "Субтитры сделал DimaTorzok"]
    assert clean_text("  Мы посчитаем.  Продолжение следует... ", h) == "Мы посчитаем."
    assert clean_text("Субтитры сделал DimaTorzok", h) == ""
    assert clean_text("субтитры сделал dimatorzok", h) == ""
    assert clean_text("Обычный текст", h) == "Обычный текст"


def test_prompt_is_terms_only_by_default():
    """Имена — главный источник утечки промпта, поэтому по умолчанию их в промпте нет."""
    assert build_prompt(["Иван Сидоров"], ["CDP", "Омни"]) == "CDP, Омни."
    assert build_prompt(["Иван Сидоров"], []) == ""


def test_prompt_adds_participants_only_when_asked():
    p = build_prompt(["Иван Сидоров"], ["CDP"], include_participants=True)
    assert p == "Owner, Иван Сидоров. CDP."
    assert build_prompt([], ["CDP"], include_participants=True) == "CDP."


def test_prompt_caps_glossary_at_forty_eight_terms():
    p = build_prompt([], [f"термин{i}" for i in range(200)])
    assert p.startswith("термин0,") and "термин47" in p and "Термины" not in p
    assert "термин48" not in p and len(p) <= 600


def test_prompt_holds_terms_and_a_score_of_surnames():
    terms = [f"термин{i}" for i in range(12)]
    names = [f"Фамилия{i}" for i in range(20)] + [f"Система{i}" for i in range(14)]
    p = build_prompt([], terms + names)
    assert "термин11" in p and "Фамилия19" in p and "Система13" in p and len(p) <= 600


def test_prompt_caps_even_without_comma_in_truncated_prefix():
    long_term = "x" * 700
    p = build_prompt([], [long_term])
    assert len(p) <= 600


def test_clean_leaves_no_punctuation_debris():
    h = ["Продолжение следует"]
    assert clean_text("Ок, продолжение следует, дальше", h) == "Ок, дальше"


def _transcriber(monkeypatch, result):
    """Transcriber с подменённым mlx_whisper — настоящую модель не грузим."""
    import sys

    from transcriber.asr import Transcriber

    class FakeWhisper:
        def __init__(self):
            self.kwargs = None

        def transcribe(self, audio, **kw):
            self.kwargs = kw
            return result

    fake = FakeWhisper()
    monkeypatch.setitem(sys.modules, "mlx_whisper", fake)
    return Transcriber("model", "ru", ["Продолжение следует"]), fake


def _seg(text, start=0.0, end=1.0, no_speech=0.0, logprob=-0.3):
    return {"text": text, "start": start, "end": end, "no_speech_prob": no_speech, "avg_logprob": logprob}


def test_transcriber_returns_a_segment_per_whisper_segment(monkeypatch):
    import numpy as np

    result = {"text": " Первое. Второе.", "segments": [
        _seg(" Первое.", 0.0, 1.5), _seg(" Второе.", 2.0, 3.5)]}
    t, fake = _transcriber(monkeypatch, result)
    got = t(np.zeros(16000, dtype="float32"), "промпт")
    assert got == [Segment(0.0, 1.5, "Первое."), Segment(2.0, 3.5, "Второе.")]
    assert fake.kwargs["initial_prompt"] == "промпт"
    assert fake.kwargs["condition_on_previous_text"] is True   # блок длинный, контекст внутри него нужен


def test_transcriber_drops_silent_and_low_confidence_segments(monkeypatch):
    import numpy as np

    result = {"text": "", "segments": [
        _seg(" Первое.", 0.0, 1.0),
        _seg(" Тишина.", 1.0, 2.0, no_speech=0.9),
        _seg(" Бред.", 2.0, 3.0, logprob=-1.5),
        _seg(" Второе.", 3.0, 4.0),
    ]}
    t, _ = _transcriber(monkeypatch, result)
    assert [s.text for s in t(np.zeros(16000, dtype="float32"))] == ["Первое.", "Второе."]


def test_transcriber_cleans_hallucinations_and_drops_empty_segments(monkeypatch):
    import numpy as np

    result = {"text": "", "segments": [
        _seg(" Продолжение следует", 0.0, 1.0), _seg(" Есть текст.", 1.0, 2.0)]}
    t, _ = _transcriber(monkeypatch, result)
    assert [s.text for s in t(np.zeros(16000, dtype="float32"))] == ["Есть текст."]


def test_transcriber_falls_back_to_one_segment_over_the_whole_block(monkeypatch):
    import numpy as np

    t, _ = _transcriber(monkeypatch, {"text": " Есть текст. Продолжение следует"})
    assert t(np.zeros(32000, dtype="float32")) == [Segment(0.0, 2.0, "Есть текст.")]


def test_transcriber_survives_segments_without_time_and_quality_fields(monkeypatch):
    import numpy as np

    t, _ = _transcriber(monkeypatch, {"text": " Текст.", "segments": [{"text": " Текст."}]})
    assert t(np.zeros(16000, dtype="float32")) == [Segment(0.0, 0.0, "Текст.")]


def _mlx(monkeypatch):
    """Подменённый mlx.core: записывает лимит кеша и сбросы, Metal не трогаем."""
    import importlib
    import sys
    import types

    fake = types.SimpleNamespace(limits=[], cleared=0)
    fake.set_cache_limit = lambda n: fake.limits.append(n) or 0
    fake.clear_cache = lambda: setattr(fake, "cleared", fake.cleared + 1)
    monkeypatch.setitem(sys.modules, "mlx.core", fake)
    monkeypatch.setattr(importlib.import_module("mlx"), "core", fake, raising=False)
    return fake


def test_transcriber_caps_mlx_buffer_cache_and_releases_it(monkeypatch):
    from transcriber.asr import Transcriber

    _transcriber(monkeypatch, {})            # подменяет mlx_whisper
    mx = _mlx(monkeypatch)
    t = Transcriber("model", "ru", [], cache_mb=512)
    assert mx.limits == [512 * 2 ** 20]
    t.release()
    assert mx.cleared == 1


def test_transcriber_without_cache_limit_never_touches_mlx(monkeypatch):
    import sys

    from transcriber.asr import Transcriber

    _transcriber(monkeypatch, {})
    monkeypatch.setitem(sys.modules, "mlx.core", None)   # импорт упал бы, если бы его попробовали
    Transcriber("model", "ru", []).release()


def test_prompt_names_the_configured_owner():
    assert build_prompt(["Светлана"], [], include_participants=True, owner="Анна Петрова").startswith("Анна Петрова, Светлана.")


def test_word_alignment_uses_offsets_in_the_exact_cleaned_text(monkeypatch):
    import numpy as np
    from transcriber.asr import Word

    line = _seg("  «Да»,  да!  Дальше — тест-драйв. ", 0., 3.)
    line["words"] = [
        {"word": " «Да»,", "start": 0., "end": .3},
        {"word": " да!", "start": .4, "end": .8},
        {"word": " Дальше", "start": 1., "end": 1.4},
        {"word": " —", "start": 1.4, "end": 1.4},
        {"word": " тест", "start": 1.8, "end": 2.},
        {"word": "-", "start": 2., "end": 2.},
        {"word": "драйв.", "start": 2., "end": 3.},
    ]
    t, fake = _transcriber(monkeypatch, {"segments": [line]})
    audio = np.zeros(48000)
    segment, = t.timed(audio, "подсказка")
    assert fake.kwargs["word_timestamps"] is True
    assert fake.kwargs["initial_prompt"] == "подсказка"
    assert segment.text == "«Да», да! Дальше — тест-драйв."
    assert segment.words == (Word(0., .3, 0), Word(.4, .8, 6), Word(1., 1.4, 10), Word(1.8, 3., 19))
    assert t(audio) == [Segment(0., 3., segment.text)]
    assert not fake.kwargs.get("word_timestamps")


def test_timed_refuses_to_guess_when_words_are_corrupt_or_cleaning_removed_text(monkeypatch):
    import numpy as np

    first = {"word": " a", "start": 0., "end": .5}
    last = {"word": " b", "start": .5, "end": 1.}
    for words in (None, [None], [first], [first, dict(last, word=" c")],
                  [first, dict(last, start=.3)], [first, dict(last, end=.5)],
                  [first, dict(last, start=float("nan"))], [first, dict(last, end=1.1)],
                  [first, dict(last, start=False)], [dict(first, word=1), last]):
        line = dict(_seg(" a b"), words=words)
        t, _ = _transcriber(monkeypatch, {"segments": [line]})
        assert t.timed(np.zeros(16000)) == [Segment(0., 1., "a b")]
    line = dict(_seg(" Продолжение следует. Да."), words=[
        {"word": " Продолжение следует.", "start": 0., "end": .5},
        {"word": " Да.", "start": .5, "end": 1.},
    ])
    t, _ = _transcriber(monkeypatch, {"segments": [line]})
    assert t.timed(np.zeros(16000)) == [Segment(0., 1., "Да.")]


def test_timed_falls_back_to_plain_asr_when_alignment_raises(monkeypatch):
    import numpy as np

    t, fake = _transcriber(monkeypatch, {})
    attempts = []

    def run(audio, **kwargs):
        attempts.append(kwargs)
        if kwargs.get("word_timestamps"):
            raise RuntimeError("alignment unavailable")
        return {"segments": [_seg(" Да."), _seg(" Нет.", no_speech=.99)]}

    fake.transcribe = run
    assert t.timed(np.zeros(16000), "слово") == [Segment(0., 1., "Да.")]
    assert len(attempts) == 2 and all(opts["initial_prompt"] == "слово" for opts in attempts)


def test_timed_handles_mlx_numpy_scalars_and_nonspace_tokenization(monkeypatch):
    import numpy as np
    from transcriber.asr import Word

    # MLX получает секунды делением массива индексов numpy, round сохраняет numpy.float64.
    times = np.arange(4) / 2
    words = [{"word": text, "start": round(times[i], 2), "end": round(times[i + 1], 2)}
             for i, text in enumerate(["中文", "句。", " hello"])]
    t, _ = _transcriber(monkeypatch, {"segments": [dict(_seg("中文句。 hello", end=1.5), words=words)]})
    segment, = t.timed(np.zeros(24000))
    assert segment.words == (Word(0., 1., 0), Word(1., 1.5, 5))
    assert all(type(w.start) is float and type(w.end) is float for w in segment.words)


def test_timed_accepts_single_precision_decimal_boundaries_but_not_real_overruns(monkeypatch):
    import numpy as np
    from transcriber.asr import Word

    line = dict(_seg(" Первое. Второе.", start=.7, end=1.1), words=[
        {"word": " Первое.", "start": np.float32(.7), "end": np.float32(.9)},
        {"word": " Второе.", "start": .9, "end": np.float32(1.1)},
    ])
    t, _ = _transcriber(monkeypatch, {"segments": [line]})
    assert t.timed(np.zeros(20000))[0].words == (Word(.7, .9, 0), Word(.9, 1.1, 8))
    line["words"][1]["end"] = np.float32(1.101)
    assert t.timed(np.zeros(20000))[0].words == ()

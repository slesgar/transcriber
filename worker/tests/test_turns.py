from dataclasses import replace

import numpy as np
import pytest

from transcriber.asr import Segment, Word
from transcriber.blocks import Block, to_original
from transcriber.config import Config
from transcriber.pipeline import Pipeline, recluster_records
from transcriber.session import Session
from transcriber.turns import turns
from tests.conftest import FakeEmbedder, SR, fake_prob, make_session, tone


def example(freqs, step=1):
    audio = np.concatenate([tone(step, hz) for hz in freqs])
    words = []
    text = ""
    for i, _ in enumerate(freqs):
        words.append(Word(i * step, (i + 1) * step, len(text)))
        text += f"слово{i}, "
    return Block(0, len(audio), audio, lambda x: x), Segment(0, len(audio)/SR, text.strip(), tuple(words))


@pytest.mark.parametrize("freqs,starts", [
    ([440]*8, [0]),
    ([440]*4 + [880]*4, [0, 4]),
    ([440]*3 + [880]*5, [0, 3]),
    ([440]*2 + [880]*2, [0, 2]),
    ([440]*3 + [880]*3 + [440]*3, [0, 3, 6]),
    ([440]*4 + [880]*2 + [440]*4, [0, 4, 6]),
    ([440]*4 + [880]*3 + [440]*4, [0, 4, 7]),
])
def test_acoustic_change_cuts_on_words_without_tiles(freqs, starts):
    block, seg = example(freqs)
    out = turns(Config(), block, seg, FakeEmbedder(), [])
    assert [t.segment.start for t in out] == starts
    assert " ".join(t.segment.text for t in out) == seg.text
    assert all(not t.uncertain for t in out)
    assert [t.changed for t in out] == [False] + [True]*(len(out)-1)


def test_gap_and_timeline_are_in_original_clock():
    block, seg = example([440]*4 + [880]*4)
    pieces = [(0, 10*SR, 4*SR), (4*SR, 20*SR, 4*SR)]
    block.map_to_original = lambda t: to_original(pieces, SR, t)
    out = turns(Config(), block, seg, FakeEmbedder(), [(10, 14, "A"), (20, 24, "B")])
    assert [t.segment.start for t in out] == [0, 4]
    assert not any(t.uncertain for t in out)


def test_simultaneous_activity_keeps_words_but_isolates_dirty_middle():
    block, seg = example([440]*4 + [880]*4)
    out = turns(Config(), block, seg, FakeEmbedder(), [(0, 5, "A"), (3, 8, "B")])
    assert [(t.segment.start, t.segment.end, t.uncertain) for t in out] == [
        (0, 3, False), (3, 5, True), (5, 8, False)]
    assert " ".join(t.segment.text for t in out) == seg.text


def test_tiles_alone_cannot_split_the_same_voice():
    block, seg = example([440]*8)
    out = turns(Config(), block, seg, FakeEmbedder(), [(0, 4, "A"), (4, 8, "B")])
    assert len(out) == 1 and out[0].segment.text == seg.text


def test_changed_voice_with_no_word_alignment_does_not_train_or_invent_text():
    block, seg = example([440]*4 + [880]*4)
    out = turns(Config(), block, replace(seg, words=()), FakeEmbedder(), [])
    assert len(out) == 1 and out[0].uncertain and out[0].segment.text == seg.text


def test_invalid_window_never_creates_false_change():
    block, seg = example([440]*4 + [880]*4)
    for bad in [np.array([np.nan, 0.]), np.zeros(2)]:
        out = turns(Config(), block, seg, lambda a: bad, [])
        assert len(out) == 1 and out[0].uncertain


def test_pipeline_splits_and_reloads_without_merging_back(vault, tmp_path):
    cfg = Config(vault_root=vault, sessions_dir=tmp_path/"sessions", voices_dir=tmp_path/"voices")
    s = Session.load(make_session(cfg.sessions_dir))
    s.sys_pcm.touch()
    s.mic_pcm.touch()
    block, seg = example([440]*3 + [880]*3 + [440]*3)
    block.map_to_original = lambda t: t+10
    class Aligned:
        def timed(self, audio, prompt):
            return [seg]
        def __call__(self, audio, prompt):
            raise AssertionError("sys should use timed transcription")

    def close_voices(a):
        return np.array([1., 0.]) if FakeEmbedder()(a)[4] else np.array([.2, .98])

    pipe = Pipeline(cfg, s, Aligned(), close_voices, lambda: fake_prob)
    pipe._handle_block("sys", block)
    assert [r.start for r in s.state.records] == [10, 13, 16]
    assert [r.speaker for r in s.state.records] == ["Speaker 1", "Speaker 2", "Speaker 1"]
    s.save_state()
    st = Session.load(s.dir).state
    recluster_records(cfg, st, session_id=s.meta.id)
    assert [r.speaker for r in st.records] == ["Speaker 1", "Speaker 2", "Speaker 1"]
    assert " ".join(r.text for r in st.records) == seg.text


def test_borderline_change_is_not_a_clean_training_sample():
    block, seg = example([440]*4 + [880]*4)

    def similar(a):
        return np.array([1., 0.]) if FakeEmbedder()(a)[4] else np.array([.53, .848])

    out = turns(Config(voice_match_similarity=.6), block, seg, similar, [])
    assert len(out) == 1 and out[0].uncertain and out[0].segment.text == seg.text


def test_short_tail_is_excluded_without_forcing_a_short_new_speaker():
    block, seg = example([440, 440, 440, 880, 880, 880], .5)
    out = turns(Config(), block, seg, FakeEmbedder(), [])
    assert len(out) == 1 and out[0].uncertain and not out[0].changed


def test_short_same_voice_stays_eligible():
    block, seg = example([440]*3)
    assert not turns(Config(), block, seg, FakeEmbedder(), [])[0].uncertain


def test_no_overlap_at_touching_tile_edges():
    block, seg = example([440]*4 + [880]*4)
    out = turns(Config(), block, seg, FakeEmbedder(), [(0, 4, "А"), (4, 8, "Б")])
    assert [p.segment.start for p in out] == [0, 4]
    assert not any(t.uncertain for t in out)


def test_bad_alignment_preserves_original_text_and_suppresses_training(vault, tmp_path):
    cfg = Config(vault_root=vault, sessions_dir=tmp_path/"sessions", voices_dir=tmp_path/"voices")
    s = Session.load(make_session(cfg.sessions_dir))
    s.sys_pcm.touch()
    s.mic_pcm.touch()
    block, seg = example([440]*3 + [880]*3)
    pipe = Pipeline(cfg, s, lambda a, p: [replace(seg, words=())], FakeEmbedder(), lambda: fake_prob)
    pipe._handle_block("sys", block)
    assert len(s.state.records) == 1
    assert s.state.records[0].text == seg.text and s.state.records[0].voice_uncertain
    assert not s.state.embeddings


def test_clean_turns_on_either_side_of_simultaneous_speech_reach_training(vault, tmp_path):
    import json
    cfg = Config(vault_root=vault, sessions_dir=tmp_path/"sessions", voices_dir=tmp_path/"voices")
    s = Session.load(make_session(cfg.sessions_dir))
    s.sys_pcm.touch()
    s.mic_pcm.touch()
    rows = [{"t": t, "participants": [{"name": n, "active": True} for n in names]}
            for t, names in [(0, ["А"]), (3, ["А", "Б"]), (5, ["Б"])]]
    (s.dir/"talk.jsonl").write_text("".join(json.dumps(row)+"\n" for row in rows))
    block, seg = example([440]*4 + [880]*4)
    pipe = Pipeline(cfg, s, lambda a, p: [seg], FakeEmbedder(), lambda: fake_prob)
    pipe._handle_block("sys", block)
    assert [(r.start, r.end, r.emb) for r in s.state.records] == [(0, 3, 0), (3, 5, None), (5, 8, 1)]
    assert s.state.records[1].voice_uncertain
    assert len(s.state.embeddings) == 2
    pipe.finalize()
    assert " ".join(r.text for r in s.state.records) == seg.text
    assert s.state.records[1].speaker == "Голос не определён"
    assert s.state.records[0].speaker != s.state.records[2].speaker


def test_confirmed_boundary_survives_close_full_vectors_and_stale_tile(vault, tmp_path):
    import json
    cfg = Config(vault_root=vault, sessions_dir=tmp_path/"sessions", voices_dir=tmp_path/"voices")
    s = Session.load(make_session(cfg.sessions_dir))
    s.sys_pcm.touch()
    s.mic_pcm.touch()
    row = {"t": 0, "participants": [{"name": "Лира", "active": True}]}
    (s.dir/"talk.jsonl").write_text(json.dumps(row)+"\n")
    block, seg = example([440]*4 + [880]*4)

    def embed(a):
        return np.array([1., 0.]) if len(a) > 2*SR else FakeEmbedder()(a)

    pipe = Pipeline(cfg, s, lambda a, p: [seg], embed, lambda: fake_prob)
    pipe._handle_block("sys", block)
    a, b = s.state.records
    assert a.speaker != b.speaker and b.talk is None
    pipe.finalize()
    a, b = s.state.records
    assert a.speaker != b.speaker and b.talk is None


def test_discarded_text_does_not_generate_training_vectors(vault, tmp_path):
    cfg = Config(vault_root=vault, sessions_dir=tmp_path/"sessions", voices_dir=tmp_path/"voices")
    s = Session.load(make_session(cfg.sessions_dir))
    s.sys_pcm.touch()
    s.mic_pcm.touch()
    block, seg = example([440]*3)
    pipe = Pipeline(cfg, s, lambda a, p: [replace(seg, text="Аааааааа")], FakeEmbedder(), lambda: fake_prob)
    pipe._handle_block("sys", block)
    assert not s.state.records[0].text and not s.state.embeddings


@pytest.mark.parametrize("freqs", [[880] + [440]*6, [440]*6 + [880]])
def test_short_change_at_edge_never_becomes_a_reference(freqs):
    block, seg = example(freqs)
    # A speaker with more time dominates a mixed two-second embedding.
    def dominant(x):
        return FakeEmbedder()(tone(1,440)) if len(x) > SR else FakeEmbedder()(x)
    out = turns(Config(), block, seg, dominant, [])
    assert len(out) == 1 and out[0].uncertain


def test_actual_library_gets_only_clean_outer_clips(vault, tmp_path):
    import json
    from transcriber.voices import VoiceLibrary
    from transcriber.pipeline import TALK_LEARN_MIN_EMB
    cfg = Config(vault_root=vault, sessions_dir=tmp_path/"sessions", voices_dir=tmp_path/"voices")
    s = Session.load(make_session(cfg.sessions_dir))
    s.sys_pcm.touch()
    s.mic_pcm.touch()
    rows = []
    for i in range(TALK_LEARN_MIN_EMB):
        for t, names in [(0, ["Лира"]), (3, ["Лира", "Миро"]), (5, ["Миро"]), (8, [])]:
            rows.append({"t": 10*i+t, "participants": [{"name": n, "active": True} for n in names]})
    (s.dir/"talk.jsonl").write_text("".join(json.dumps(row)+"\n" for row in rows))
    block, seg = example([440]*3 + [660]*2 + [880]*3)
    pipe = Pipeline(cfg, s, lambda a, p: [seg], FakeEmbedder(), lambda: fake_prob)
    for i in range(TALK_LEARN_MIN_EMB):
        block.map_to_original = lambda t, offset=10*i: t+offset
        pipe._handle_block("sys", block)
    pipe.finalize()
    library = VoiceLibrary(cfg.voices_dir)
    for name, freq in [("Лира",440), ("Миро",880)]:
        profile = library.get(name)
        assert profile and len(profile.samples) == TALK_LEARN_MIN_EMB
        assert all(np.allclose(x.v, FakeEmbedder()(tone(3,freq))) for x in profile.samples)
    assert len(s.state.embeddings) == 2*TALK_LEARN_MIN_EMB


def test_can_turn_off_word_alignment(vault, tmp_path):
    cfg = Config(vault_root=vault, sessions_dir=tmp_path/"sessions", voices_dir=tmp_path/"voices",
                 speaker_turns=False)
    s = Session.load(make_session(cfg.sessions_dir))
    s.sys_pcm.touch()
    s.mic_pcm.touch()
    block, seg = example([440]*4 + [880]*4)
    class Aligned:
        def timed(self, audio, prompt):
            raise AssertionError("alignment disabled")
        def __call__(self, audio, prompt):
            return [seg]
    pipe = Pipeline(cfg, s, Aligned(), FakeEmbedder(), lambda: fake_prob)
    pipe._handle_block("sys", block)
    assert [r.text for r in s.state.records] == [seg.text]
    assert not s.state.errors

@pytest.mark.parametrize("side", [3, 4])
def test_longer_context_confirms_change_when_one_second_is_unstable(side):
    block, seg = example([440]*side + [880]*side)
    def unstable(x):
        if len(x) == SR:
            return np.array([0., 0., 1.])
        return np.array([1., 0., 0.]) if FakeEmbedder()(x)[4] else np.array([0., 1., 0.])
    result = turns(Config(), block, seg, unstable, [])
    assert [t.segment.start for t in result] == [0, side]
    assert not any(t.uncertain for t in result)

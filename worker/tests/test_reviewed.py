import json
from pathlib import Path

import pytest

from transcriber.config import Config
from transcriber.pipeline import Pipeline, recluster_records
from transcriber.session import Rec, Session, State
from transcriber.voices import VoiceLibrary
from tests.conftest import FakeAsr, FakeEmbedder, fake_prob, make_session


@pytest.fixture
def cfg(tmp_path):
    return Config(vault_root=tmp_path / "vault", voice_min_samples=2)


def meeting(cfg, sid="now", day=10, talk=None, vector=(1., 0.)):
    d = make_session(cfg.sessions_dir, sid)
    meta = d / "meta.json"
    meta.write_text(json.dumps(dict(json.loads(meta.read_text()),
                                    started_at=f"2026-06-{day:02}T10:00:00Z")))
    session = Session.load(d)
    session.state = State(
        records=[Rec("sys", i * 4, i * 4 + 4, "текст", "Speaker 1", i, talk=talk) for i in range(5)],
        embeddings=[list(vector) for _ in range(5)], speaker_of_emb=[0] * 5,
        status="finalized" if sid != "now" else "recording")
    session.save_state()
    return session


def decision(i=0, verdict="named", name="Лера", **extra):
    return dict({"start": i * 4, "end": i * 4 + 4, "emb": i, "name": name, "verdict": verdict,
                 "suggested": "Мира"}, **extra)


def review(session, *items):
    date = session.meta.started_at.date()
    (session.dir / "voice-review.json").write_text(json.dumps(
        [{"session": session.meta.id, "reviewed_at": f"{date}T11:00:00Z", **item} for item in items]))


def speakers(cfg, session, **kwargs):
    recluster_records(cfg, session.state, session_id=session.meta.id, **kwargs)
    return [r.speaker for r in session.state.records]


def test_specific_feedback_beats_vote_without_relabelling_neighbours_or_learning(cfg):
    s = meeting(cfg, talk="Мира")
    s.state.records += [Rec("sys", 4, 4.1, "да", "Speaker 1"), Rec("mic", 0, 4, "текст", "Me", 0)]
    review(s, decision(), decision(1, "wrong", None), decision(2, "skip", None),
           decision(3, "wrong", None, suggested="Кира"))
    assert speakers(cfg, s) == ["Лера", "Speaker 1", "Мира", "Мира", "Мира", "Мира", "Me"]
    assert not cfg.voices_dir.exists()


@pytest.mark.parametrize("item", [decision(), decision(verdict="wrong", name=None)])
def test_contested_cluster_does_not_train(cfg, item):
    s = meeting(cfg, talk="Мира")
    review(s, item)
    speakers(cfg, s)
    assert not cfg.voices_dir.exists()


def test_skip_and_unrelated_rejection_do_not_block_a_clean_vote(cfg):
    s = meeting(cfg, talk="Мира")
    review(s, decision(0, "skip", None), decision(1, "wrong", None, suggested="Лера"))
    assert speakers(cfg, s) == ["Мира"] * 5
    assert VoiceLibrary(cfg.voices_dir).names() == ["Мира"]


def test_distinct_prior_sessions_only_and_undo_without_mutating_library_or_history(cfg):
    a, b, now = meeting(cfg, "a", 1), meeting(cfg, "b", 2), meeting(cfg)
    review(a, decision(), decision(1))
    review(now, decision(4))
    assert speakers(cfg, now) == ["Speaker 1"] * 4 + ["Лера"]
    review(b, decision(verdict="correct", suggested="Лера"))
    files = {p: p.read_bytes() for d in (a.dir, b.dir) for p in d.iterdir()}
    assert speakers(cfg, now) == ["Лера"] * 5
    assert all(p.read_bytes() == data for p, data in files.items())
    assert not cfg.voices_dir.exists()
    review(b)
    assert speakers(cfg, now) == ["Speaker 1"] * 4 + ["Лера"]


def test_match_threshold_margin_and_talk_take_precedence(cfg):
    cfg.voice_min_samples = 1
    cfg.voice_match_similarity = .9
    a, now = meeting(cfg, "a", 1, vector=(.8, .6)), meeting(cfg)
    review(a, decision())
    assert speakers(cfg, now) == ["Speaker 1"] * 5
    cfg.voice_match_similarity = .7
    assert speakers(cfg, now) == ["Лера"] * 5
    b = meeting(cfg, "b", 2, vector=(.8, .6))
    review(b, decision(name="Кира"))
    assert speakers(cfg, now) == ["Speaker 1"] * 5
    review(b)
    assert speakers(cfg, meeting(cfg, talk="Мира")) == ["Мира"] * 5


def test_ambiguity_with_stored_profile_leaves_cluster_unnamed(cfg):
    cfg.voice_min_samples = 1
    review(meeting(cfg, "a", 1), decision())
    lib = VoiceLibrary(cfg.voices_dir)
    lib.add("Мира", [[1., 0.]], "fixture")
    path = lib.path_of("Мира")
    original = path.read_bytes()
    assert speakers(cfg, meeting(cfg)) == ["Speaker 1"] * 5
    assert path.read_bytes() == original


@pytest.mark.parametrize("item", [
    decision(session="other"), decision(start=True), decision(emb=False), decision(emb=-1),
    decision(end=3.9), decision(verdict="skip"), decision(verdict="wrong"),
    decision(verdict="correct"), decision(name="Me"), decision(name="Speaker 2"),
    decision(name=""), decision(name=["Лера"]), decision(name="Лера\n## заметка"),
    decision(reviewed_at="2026-06-11T11:00:00Z"), decision(reviewed_at="bad"),
])
def test_bad_or_stale_sample_cannot_supply_the_missing_confirmation(cfg, item):
    review(meeting(cfg, "a", 1), decision())
    review(meeting(cfg, "b", 2), item)
    assert speakers(cfg, meeting(cfg)) == ["Speaker 1"] * 5


@pytest.mark.parametrize("kind", ["private", "future", "recording", "mic", "invalid", "no_review",
                                  "meta.json", "state.json", "voice-review.json", "embeddings.npz", "dir"])
def test_skips_unsafe_sources(cfg, tmp_path, kind):
    review(meeting(cfg, "a", 1), decision())
    b = meeting(cfg, "b", 11 if kind == "future" else 2)
    if kind != "no_review":
        review(b, decision())
    if kind == "private":
        meta = b.dir / "meta.json"
        meta.write_text(json.dumps(dict(json.loads(meta.read_text()), private=True)))
    elif kind in ("recording", "mic"):
        b.state.status = "recording" if kind == "recording" else "finalized"
        if kind == "mic":
            b.state.records[0].channel = "mic"
        b.save_state()
    elif kind == "invalid":
        (b.dir / "voice-review.json").write_text("{")
    elif kind.endswith((".json", ".npz")) or kind == "dir":
        p = b.dir if kind == "dir" else b.dir / kind
        p.symlink_to(p.rename(tmp_path / kind))
    assert speakers(cfg, meeting(cfg)) == ["Speaker 1"] * 5


def test_never_open_unreviewed_state_or_private_target_reviews(cfg, monkeypatch):
    old, now = meeting(cfg, "old", 1), meeting(cfg)
    review(now, decision())
    read_text = Path.read_text

    def guarded_read(path, *args, **kwargs):
        assert path != old.dir / "state.json"
        assert path != now.dir / "voice-review.json" or not private
        return read_text(path, *args, **kwargs)

    monkeypatch.setattr(Path, "read_text", guarded_read)
    private = True
    assert speakers(cfg, now, private=True) == ["Speaker 1"] * 5
    private = False
    assert speakers(cfg, now)[0] == "Лера"


def test_unique_interval_survives_embedding_renumbering_but_not_ambiguity(cfg):
    session = meeting(cfg)
    review(session, decision(emb=8))
    assert speakers(cfg, session)[0] == "Лера"
    session.state.records[1].start = 0
    session.state.records[1].end = 4
    assert speakers(cfg, session) == ["Speaker 1"] * 5


def test_injected_library_avoids_all_review_data(cfg):
    cfg.voice_min_samples = 1
    review(meeting(cfg, "a", 1), decision())
    now = meeting(cfg)
    review(now, decision())
    assert speakers(cfg, now, library=VoiceLibrary(cfg.voices_dir)) == ["Speaker 1"] * 5


def test_conflicting_answers_do_not_name_or_train(cfg):
    cfg.voice_min_samples = 1
    s = meeting(cfg, "a", 1, talk="Мира")
    review(s, decision(), decision(name="Кира"))
    assert speakers(cfg, s) == ["Мира"] * 5
    assert not cfg.voices_dir.exists()
    assert speakers(cfg, meeting(cfg)) == ["Speaker 1"] * 5


@pytest.mark.parametrize("kind", ["duplicate", "missing", "nan", "broken", "invalid_clusters"])
def test_exclude_unreliable_vectors(cfg, kind):
    cfg.voice_min_samples = 1
    source = meeting(cfg, "a", 1)
    review(source, decision())
    if kind == "duplicate":
        source.state.records[1].emb = 0
    elif kind == "missing":
        source.state.records[0].emb = None
    elif kind == "nan":
        source.state.embeddings[0][1] = float("nan")
    elif kind == "invalid_clusters":
        source.state.speaker_of_emb = "wrong"
    source.save_state()
    if kind == "broken":
        (source.dir / "embeddings.npz").write_bytes(b"PK\x03\x04")
    assert speakers(cfg, meeting(cfg)) == ["Speaker 1"] * 5


def test_live_review_reaches_final_raw_and_persisted_record(cfg, vault):
    cfg.vault_root = vault
    s = meeting(cfg)
    s.mic_pcm.touch()
    s.sys_pcm.touch()
    review(s, decision())
    Pipeline(cfg, s, FakeAsr(), FakeEmbedder(), lambda: fake_prob).finalize()
    saved = Session.load(s.dir).state
    assert saved.status == "finalized"
    assert [r.speaker for r in saved.records] == ["Лера"] + ["Speaker 1"] * 4
    assert Path(saved.raw_path).read_text().count("Лера: текст") == 1


def test_multiple_recordings_of_one_meeting_count_once(cfg):
    a, b, now = meeting(cfg, "a", 1), meeting(cfg, "b", 2), meeting(cfg)
    a.state.continued_by, b.state.continues = "b", "a"
    for s in (a, b):
        s.state.raw_path = "shared.md"
        s.save_state()
        review(s, decision())
    assert speakers(cfg, now) == ["Speaker 1"] * 5
    review(meeting(cfg, "c", 3), decision())
    assert speakers(cfg, now) == ["Лера"] * 5
    now.state.raw_path = "shared.md"
    assert speakers(cfg, now) == ["Speaker 1"] * 5


def test_incompatible_reviews_do_not_displace_a_stored_voice(cfg):
    lib = VoiceLibrary(cfg.voices_dir)
    lib.add("Лера", [[1., 0.]] * 10, "fixture")
    for day in (1, 2):
        review(meeting(cfg, str(day), day, vector=(0., 1.)), decision())
    assert speakers(cfg, meeting(cfg)) == ["Лера"] * 5
    assert speakers(cfg, meeting(cfg, vector=(0., 1.))) == ["Speaker 1"] * 5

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


def test_mixed_labels_just_the_utterance_without_training_and_can_be_undone(cfg):
    s = meeting(cfg, talk="Мира")
    review(s, decision(2, "mixed", None, emb=99))
    assert speakers(cfg, s) == ["Мира"] * 2 + ["Несколько голосов"] + ["Мира"] * 2
    assert not cfg.voices_dir.exists()  # четыре чистых образца, для автообучения нужно пять
    review(s)
    assert speakers(cfg, s) == ["Мира"] * 5
    assert VoiceLibrary(cfg.voices_dir).get("Мира").count == 5


def test_mixed_does_not_supply_deciding_vote_or_embedding(cfg):
    s = meeting(cfg, talk="Мира")
    for r in s.state.records[3:]:
        r.talk = None
    review(s, decision(0, "mixed", None))
    assert speakers(cfg, s) == ["Несколько голосов"] + ["Speaker 1"] * 4
    VoiceLibrary(cfg.voices_dir).add("Лера", [[1., 0.]], "elsewhere:talk")
    cfg.voice_min_samples = 5
    assert speakers(cfg, s) == ["Несколько голосов"] + ["Speaker 1"] * 4
    cfg.voice_min_samples = 4
    assert speakers(cfg, s) == ["Несколько голосов"] + ["Лера"] * 4


def test_mixed_does_not_block_other_clean_samples_for_auto_or_cli_learning(cfg):
    from transcriber.cli import learn
    s = meeting(cfg, talk="Мира")
    s.state.records.append(Rec("sys", 20, 24, "ещё", "Speaker 1", 5, talk="Мира"))
    s.state.embeddings.append([1., 0.])
    s.state.speaker_of_emb.append(0)
    s.save_state()
    review(s, decision(0, "mixed", None))
    speakers(cfg, s)
    assert VoiceLibrary(cfg.voices_dir).get("Мира").count == 5
    assert learn(cfg, s.meta.id, {"Speaker 1": "Лера"}) == [("Лера", "Speaker 1", 5)]


@pytest.mark.parametrize("source", ["a:talk", "a:Speaker 1"])
def test_late_mixed_quarantines_only_matching_source_and_vector_in_memory(cfg, source):
    cfg.voice_match_similarity = .6
    a = meeting(cfg, "a", 1, vector=(1.234, 0.123))
    review(a, decision(0, "mixed", None))
    lib = VoiceLibrary(cfg.voices_dir)
    lib.add("Мира", [[1.234, 0.123], [0., 1.]], source)
    path = lib.path_of("Мира")
    original = path.read_bytes()
    assert speakers(cfg, meeting(cfg)) == ["Speaker 1"] * 5
    assert speakers(cfg, meeting(cfg, vector=(0., 1.))) == ["Мира"] * 5
    assert path.read_bytes() == original
    review(a)
    assert speakers(cfg, meeting(cfg)) == ["Мира"] * 5
    review(a, decision(0, "mixed", None))
    lib.add("Лера", [[1.234, 0.123]], "other:talk")
    assert speakers(cfg, meeting(cfg)) == ["Лера"] * 5


def test_mixed_does_not_leak_into_private_or_injected_runs(cfg):
    s = meeting(cfg)
    review(s, decision(0, "mixed", None))
    assert speakers(cfg, s, private=True) == ["Speaker 1"] * 5
    assert speakers(cfg, s, library=VoiceLibrary(cfg.voices_dir)) == ["Speaker 1"] * 5


def test_tile_change_is_a_warning_and_needs_confirmation_for_autolearn(cfg):
    s = meeting(cfg)
    spans = [(0., 1., "Лера"), (1., 4., "Мира"), (4., 20., "Мира")]
    assert speakers(cfg, s, timeline=spans) == ["Мира"] * 5
    assert [r.possible_mix for r in s.state.records] == [True, False, False, False, False]
    assert not cfg.voices_dir.exists()
    review(s, decision(0, "correct", "Мира"))
    assert speakers(cfg, s, timeline=spans) == ["Мира"] * 5
    assert VoiceLibrary(cfg.voices_dir).get("Мира").count == 5


def test_simultaneous_active_tiles_warn_on_live_and_final_records(cfg, vault):
    cfg.vault_root = vault
    s = meeting(cfg)
    s.mic_pcm.touch()
    s.sys_pcm.touch()
    rows = [{"t": t, "participants": [{"name": n, "active": True} for n in names]}
            for t, names in [(0, ["Мира", "Лера"]), (4, ["Мира"])]]
    (s.dir / "talk.jsonl").write_text("".join(json.dumps(row) + "\n" for row in rows))
    pipe = Pipeline(cfg, s, FakeAsr(), FakeEmbedder(), lambda: fake_prob)
    live = Rec("sys", 0, 4, "текст", "Speaker 1")
    pipe._place("sys", live, None, None)
    assert live.possible_mix
    s.state.records.pop()
    pipe.finalize()
    assert [r.possible_mix for r in Session.load(s.dir).state.records] == [True] + [False] * 4


def test_suspect_votes_alone_cannot_train_a_clean_cluster(cfg):
    s = meeting(cfg)
    for i in range(3):
        s.state.records.append(Rec("sys", 20+i*4, 24+i*4, "да", "Speaker 1", i+5,
                                   talk="Мира", possible_mix=True))
        s.state.embeddings.append([1., 0.])
        s.state.speaker_of_emb.append(0)
    assert speakers(cfg, s) == ["Мира"] * 8
    assert not cfg.voices_dir.exists()


def test_every_sample_mixed_and_no_mic_label_leak(cfg):
    s = meeting(cfg, talk="Мира")
    review(s, *(decision(i, "mixed", None) for i in range(5)))
    s.state.records.append(Rec("mic", 0, 4, "текст", "Me", 0))
    assert speakers(cfg, s) == ["Несколько голосов"] * 5 + ["Me"]
    assert not s.state.speaker_names
    assert not cfg.voices_dir.exists()


def test_previous_mix_not_used_for_guest_on_mic(cfg):
    cfg.owner_name = "Юна"
    cfg.owner_min_samples = 1
    cfg.owner_autolearn = False
    a = meeting(cfg, "a", 1)
    review(a, decision(0, "mixed", None))
    lib = VoiceLibrary(cfg.voices_dir)
    lib.add("Мира", [[1., 0.]], "a:talk")
    lib.add("Юна", [[0., 1.]], "a:mic")
    s = meeting(cfg)
    s.state = State(mic_embeddings=[[0., 1.]] * 4 + [[1., 0.]] * 4,
                    records=[Rec("mic", i*4, i*4+4, "да", "Me", i) for i in range(8)])
    assert "Мира" not in speakers(cfg, s)
    review(a)
    assert "Мира" in speakers(cfg, s)


def test_mixed_overlap_does_not_train_or_relabel_the_neighbor(cfg):
    from transcriber.cli import learn
    s = meeting(cfg, talk="Мира")
    s.state.records[0].end = 5
    s.state.records[2].start = 7
    s.save_state()
    review(s, decision(1, "mixed", None))
    labels = speakers(cfg, s)
    assert labels[1] == "Несколько голосов" and labels.count("Несколько голосов") == 1
    assert labels[3:] == ["Speaker 1"] * 2
    assert learn(cfg, s.meta.id, {"Speaker 1": "Лера"}) == [("Лера", "Speaker 1", 2)]


def test_mixed_resegmentation_excludes_confirmed_and_stored_clips_but_not_touching(cfg):
    cfg.voice_min_samples = 1
    a = meeting(cfg, "a", 1, talk="Мира")
    a.state.records[0].end = 5
    a.save_state()
    review(a, decision(0, end=5), decision(0, "mixed", None, start=1, end=4))
    assert "Несколько голосов" not in speakers(cfg, a)
    assert not cfg.voices_dir.exists()
    VoiceLibrary(cfg.voices_dir).add("Лера", [[1., 0.]], "a:talk")
    assert speakers(cfg, meeting(cfg)) == ["Speaker 1"] * 5
    review(a, decision(1), decision(0, "mixed", None, start=1, end=4))
    assert speakers(cfg, meeting(cfg)) == ["Лера"] * 5


def test_unsafe_interval_excludes_overlapping_sys_but_not_touching_or_mic(cfg):
    from transcriber.cli import learn
    from transcriber.reviewed import uncertain_indices

    s = meeting(cfg, "a", 1)
    s.state.records[1].voice_uncertain = True
    s.state.records.extend([Rec("sys", 6., 12., None, "Speaker 1", None, voice_uncertain=True),
                            Rec("mic", 12., 20., "я", "Me", 0, voice_uncertain=True)])
    s.state.records.reverse()
    s.save_state()
    data = json.loads((s.dir / "state.json").read_text())
    assert [r.get("voice_uncertain") for r in data["records"]] == [True, True, None, None, None, True, None]
    loaded = Session.load(s.dir).state
    assert uncertain_indices(loaded) == {1, 2}
    assert learn(cfg, s.meta.id, {"Speaker 1": "Лера"}) == [("Лера", "Speaker 1", 3)]


def test_unsafe_evidence_keeps_explicit_answers_without_teaching_future_meetings(cfg):
    from transcriber.reviewed import reviewed_voices

    cfg.voice_min_samples = 1
    prior = meeting(cfg, "prior", 1)
    prior.state.records[0].voice_uncertain = True
    prior.state.records.append(Rec("sys", 6., 8., None, "Speaker 1", None, voice_uncertain=True))
    prior.save_state()
    review(prior, decision(0), decision(1), decision(2, "mixed", None))
    answers, _, _ = reviewed_voices(cfg, prior.meta.id, prior.state, VoiceLibrary(cfg.voices_dir))
    assert answers[0].name == answers[1].name == "Лера"
    assert answers[2].mixed
    assert speakers(cfg, meeting(cfg)) == ["Speaker 1"] * 5
    review(prior, decision(0), decision(1), decision(2, "mixed", None), decision(3))
    assert speakers(cfg, meeting(cfg)) == ["Лера"] * 5


def test_unsafe_previously_reviewed_sample_cannot_teach_from_same_stored_source(cfg):
    prior = meeting(cfg, "prior", 1)
    prior.state.records[0].voice_uncertain = True
    prior.save_state()
    review(prior, decision(0))
    lib = VoiceLibrary(cfg.voices_dir)
    lib.add("Лера", [[1., 0.]], "prior:talk")
    before = lib.path_of("Лера").read_bytes()
    assert speakers(cfg, meeting(cfg)) == ["Speaker 1"] * 5
    assert lib.path_of("Лера").read_bytes() == before
    lib.add("Лера", [[1., 0.]], "other:talk")
    assert speakers(cfg, meeting(cfg)) == ["Лера"] * 5


def test_verified_turn_round_trip_keeps_legacy_schema_sparse(cfg):
    s = meeting(cfg)
    s.state.records[1].turn_start = True
    s.save_state()
    rows = json.loads((s.dir / "state.json").read_text())["records"]
    assert [r.get("turn_start") for r in rows] == [None, True, None, None, None]
    assert [r.turn_start for r in Session.load(s.dir).state.records] == [False, True, False, False, False]
    assert Rec("sys", 0, 1, "слово", "Speaker 1", 0, None, None, True).possible_mix

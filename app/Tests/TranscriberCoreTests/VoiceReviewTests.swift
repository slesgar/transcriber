import Foundation
import Testing
@testable import TranscriberCore

struct VoiceReviewTests {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var reviews: URL { session.url.appendingPathComponent("voice-review.json") }
    private let session: SessionDir

    init() throws {
        session = try SessionStore(root: root).create(app: "manual", title: "Пример",
                                                     participants: ["Лира", "Миро", "Me", "Speaker 7"])
        try state([
            utterance(0, 0, "Лира", talk: "Лира"),
            utterance(4, 1, "Лира", talk: "Миро"),
            utterance(8, 2, "Speaker 2"),
            utterance(12, 3, "Рута"),
            utterance(16, 4, "Демо"),
            utterance(20, 1, "Гость", channel: "mic")
        ])
        try (Data(repeating: 0, count: 128_000) + Data(repeating: 7, count: 128_000)
            + Data(repeating: 8, count: 384_000)).write(to: session.sysURL)
    }

    private func utterance(_ start: Double, _ emb: Int?, _ speaker: String,
                           talk: String? = nil, channel: String = "sys",
                           duration: Double = 4, text: String? = "Пример фразы") -> [String: Any] {
        ["start": start, "end": start + duration, "emb": emb as Any, "speaker": speaker,
         "channel": channel, "talk": talk as Any, "text": text as Any]
    }

    private func state(_ records: [[String: Any]], status: String = "finalized") throws {
        try JSONSerialization.data(withJSONObject: [
            "status": status, "speaker_of_emb": [0, 0, 1, 2, 3], "records": records
        ]).write(to: session.stateURL)
    }

    @Test func liveOffersRecentDistinctVoicesOnlyWhenPCMIsFlushed() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(VoiceReview.liveCards(in: session).isEmpty)
        try state([
            utterance(0, 0, "Speaker 1"), utterance(4, 2, "Speaker 2"),
            utterance(8, 1, "Speaker 1", talk: "Рута"), utterance(12, 3, "Speaker 3"),
            utterance(17, 4, "Speaker 4"), utterance(16, 4, "Me", channel: "mic")
        ], status: "recording")
        #expect(VoiceReview.cards(in: session).isEmpty)
        let cards = VoiceReview.liveCards(in: session)
        #expect(cards.map(\.start) == [12, 8, 4, 0])
        try #require(cards.count == 4)
        #expect(cards.allSatisfy { $0.live })
        #expect(cards[0].proposed == nil)
        #expect(cards[1].proposed == "Рута")
        #expect(Set(cards[1].choices) == ["Лира", "Миро", "Рута"])
        let writer = try PcmWriter(url: session.sysURL, flushEvery: 32_000)
        defer { writer.close() }
        writer.write([Int16](repeating: 1, count: 16_000))
        #expect(VoiceReview.liveCards(in: session) == cards)
        writer.flush()
        #expect(VoiceReview.liveCards(in: session).map(\.start) == [17, 12, 8, 4, 0])
    }

    @Test func liveReopensForANewSegmentOfAnAlreadyReviewedVoice() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let first = utterance(0, 0, "Speaker 1")
        try state([first], status: "recording")
        let card = try #require(VoiceReview.liveCards(in: session).first)
        try VoiceReview.save(.named("Миро"), for: card)
        #expect(VoiceReview.liveCards(in: session).isEmpty)
        try state([first, utterance(4, 1, "Speaker 1", talk: "Лира")], status: "recording")
        let next = try #require(VoiceReview.liveCards(in: session).first)
        #expect(next.start == 4)
        try state([first, utterance(4, 1, "Speaker 1", talk: "Миро")], status: "recording")
        #expect(!VoiceReview.valid(next))
        #expect(throws: (any Error).self) { try VoiceReview.save(.correct, for: next) }
        #expect(VoiceReview.liveCards(in: session).first?.proposed == "Миро")
    }

    @Test func liveCardSurvivesNewChoicesAndRollsOffTheQueueWithoutLosingItsInterval() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let first = utterance(4, 0, "Speaker 1", talk: "Лира")
        try state([first], status: "recording")
        let card = try #require(VoiceReview.liveCards(in: session).first)
        var meta = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: session.metaURL)) as? [String: Any])
        meta["participants"] = ["Лира", "Миро", "Зета"]
        try JSONSerialization.data(withJSONObject: meta).write(to: session.metaURL)
        try state([first, utterance(8, 1, "Speaker 1"), utterance(12, 2, "Speaker 2", talk: "Рута"),
                   utterance(16, 3, "Speaker 3")], status: "recording")
        let fresh = VoiceReview.liveCards(in: session)
        #expect(fresh.map(\.start) == [16, 12, 8, 4])
        #expect(fresh.first?.choices.contains("Зета") == true)
        #expect(VoiceReview.valid(card))
        #expect(try VoiceReview.audio(card).dropFirst(44) == Data(repeating: 7, count: 128_000))
        let stateBefore = try Data(contentsOf: session.stateURL)
        try VoiceReview.save(.correct, for: card)
        try VoiceReview.undo(card)
        try VoiceReview.save(.named(" Миро "), for: card)
        #expect(try Data(contentsOf: session.stateURL) == stateBefore)
        let result = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: reviews)) as? [[String: Any]])
        #expect(result.count == 1)
        #expect(result.first?["session"] as? String == session.id)
        #expect(result.first?["start"] as? Double == 4)
        #expect(result.first?["end"] as? Double == 8)
        #expect(result.first?["suggested"] as? String == "Лира")
        #expect(result.first?["name"] as? String == "Миро")
        try state([utterance(4, 4, "Миро")])
        #expect(VoiceReview.cards(in: session).isEmpty)
        #expect(VoiceReview.liveCards(in: session).isEmpty)
        expectClosed(card)
    }

    @Test func liveRechecksStopPrivacySessionAndPCMBeforeEveryAccess() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let record = utterance(4, 1, "Speaker 1", talk: "Рута")
        try state([record], status: "recording")
        let card = try #require(VoiceReview.liveCards(in: session).first)
        try VoiceReview.save(.correct, for: card)
        #expect(VoiceReview.liveCards(in: session).isEmpty)
        #expect(throws: (any Error).self) { try VoiceReview.save(.skip, for: card) }
        let before = try Data(contentsOf: reviews)
        let meta = try Data(contentsOf: session.metaURL)
        for invalid in [["id": session.id, "private": true] as [String: Any], ["id": "other"]] {
            try JSONSerialization.data(withJSONObject: invalid).write(to: session.metaURL)
            expectClosed(card)
        }
        try meta.write(to: session.metaURL)
        try state([record], status: "processing")
        expectClosed(card)
        try state([record], status: "recording")
        let pcm = try Data(contentsOf: session.sysURL)
        try pcm.prefix(8 * 32_000 - 2).write(to: session.sysURL)
        expectClosed(card)
        try pcm.write(to: session.sysURL)
        #expect(!VoiceReview.valid(card)) // Решение уже записано.
        try session.requestStop()
        expectClosed(card)
        #expect(try Data(contentsOf: reviews) == before)
        try state([utterance(8, 2, "Рута")])
        #expect(VoiceReview.cards(in: session).first?.live == false)
    }

    @Test func selectsConflictsAndUnidentifiedVoicesAcrossDistinctClusters() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let cards = VoiceReview.cards(in: session)
        #expect(cards.map(\.start) == [4, 8, 12, 16, 0])
        let first = try #require(cards.first)
        #expect(first.title == "Пример")
        #expect(first.proposed == "Лира")
        #expect(Set(first.choices) == ["Миро", "Рута", "Лира", "Демо"])
        #expect(cards[1].proposed == nil)
    }

    @Test func rejectsUnusableOrOutOfRangeRecords() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try state([utterance(0, 0, "Me", channel: "mic"), utterance(0, 0, "Me"),
                   utterance(0, nil, "A"), utterance(0, -1, "B"), utterance(0, 5, "C"),
                   utterance(-1, 0, "D"), utterance(1, 1, "E", text: " \n "),
                   utterance(4, 2, "F", text: nil), utterance(17, 3, "G"),
                   utterance(1, 3, "H", duration: 2.9), utterance(4, 4, "I", duration: 10.1)])
        #expect(VoiceReview.cards(in: session).isEmpty)
    }

    @Test func readsOnlyRequestedPCMAsMono16kWAV() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try #require(VoiceReview.cards(in: session).first)
        let data = try VoiceReview.audio(first)
        #expect(data.prefix(4) == Data("RIFF".utf8))
        #expect(data[8..<16] == Data("WAVEfmt ".utf8))
        #expect(Array(data[20..<36]) == [1, 0, 1, 0, 128, 62, 0, 0, 0, 125, 0, 0, 2, 0, 16, 0])
        #expect(Array(data[40..<44]) == [0, 244, 1, 0])
        #expect(data.dropFirst(44) == Data(repeating: 7, count: 128_000))
    }

    @Test func savesOnlyDecisionsAndUndoesOneAcrossReopen() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let meta = try Data(contentsOf: session.metaURL)
        let state = try Data(contentsOf: session.stateURL)
        let cards = VoiceReview.cards(in: session)
        try #require(cards.count == 5)
        try VoiceReview.save(.correct, for: cards[0])
        try VoiceReview.save(.named(" Миро "), for: cards[1])
        try VoiceReview.save(.skip, for: cards[2])
        let reopened = try #require(SessionStore(root: root).open(id: session.id))
        #expect(VoiceReview.cards(in: reopened) == [cards[4], cards[3]])
        let data = try Data(contentsOf: reviews)
        let answers = try #require(try JSONSerialization.jsonObject(with: data) as? [[String: Any]])
        #expect(answers.map { $0["verdict"] as? String } == ["correct", "named", "skip"])
        #expect(answers.map { $0["name"] as? String } == ["Лира", "Миро", nil])
        #expect(answers.map { $0["emb"] as? Int } == [1, 2, 3])
        #expect(answers.first?["suggested"] as? String == "Лира")
        #expect(!String(decoding: data, as: UTF8.self).contains("Пример"))
        #expect(data.count < 2_000)
        try VoiceReview.undo(cards[0])
        #expect(VoiceReview.cards(in: reopened) == [cards[0]] + cards.suffix(2))
        try VoiceReview.save(.wrong, for: cards[0])
        #expect(try String(contentsOf: reviews, encoding: .utf8).contains("wrong"))
        #expect(try Data(contentsOf: session.stateURL) == state)
        #expect(try Data(contentsOf: session.metaURL) == meta)
    }

    @Test func rejectsUnknownConfirmationAndEmptyName() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let unknown = try #require(VoiceReview.cards(in: session).first { $0.proposed == nil })
        #expect(throws: (any Error).self) { try VoiceReview.save(.correct, for: unknown) }
        #expect(throws: (any Error).self) { try VoiceReview.save(.named("  "), for: unknown) }
        #expect(!FileManager.default.fileExists(atPath: reviews.path))
    }

    private func expectClosed(_ card: VoiceCard) {
        #expect(VoiceReview.cards(in: session).isEmpty)
        if card.live { #expect(VoiceReview.liveCards(in: session).isEmpty) }
        #expect(!VoiceReview.valid(card))
        #expect(throws: (any Error).self) { try VoiceReview.audio(card) }
        #expect(throws: (any Error).self) { try VoiceReview.save(.skip, for: card) }
        #expect(throws: (any Error).self) { try VoiceReview.undo(card) }
    }

    @Test func rechecksPrivateAndMalformedMetadataBeforeAccess() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let card = try #require(VoiceReview.cards(in: session).first)
        try VoiceReview.save(.wrong, for: card)
        let before = try Data(contentsOf: reviews)
        let data = try Data(contentsOf: session.metaURL)
        var meta = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        for flag: Any in [true, "false", 0, NSNull()] {
            meta["private"] = flag
            try JSONSerialization.data(withJSONObject: meta).write(to: session.metaURL)
            expectClosed(card)
        }
        meta["private"] = false
        meta["id"] = "different"
        try JSONSerialization.data(withJSONObject: meta).write(to: session.metaURL)
        expectClosed(card)
        try Data("{".utf8).write(to: session.metaURL)
        expectClosed(card)
        #expect(try Data(contentsOf: reviews) == before)
    }

    @Test func rejectsChangedStatusTruncationAndMissingAudio() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let card = try #require(VoiceReview.cards(in: session).first)
        let original = try Data(contentsOf: session.stateURL)
        try state([utterance(4, 1, "Лира")], status: "recording")
        expectClosed(card)
        try original.write(to: session.stateURL)
        try Data(repeating: 1, count: 127_998).write(to: session.sysURL)
        expectClosed(card)
        try FileManager.default.removeItem(at: session.sysURL)
        expectClosed(card)
    }

    @Test func rejectsSymlinksAndPreservesDamagedReviewFile() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let card = try #require(VoiceReview.cards(in: session).first)
        let fm = FileManager.default
        try VoiceReview.save(.wrong, for: card)
        for url in [reviews, session.metaURL, session.stateURL, session.sysURL] {
            let target = root.appendingPathComponent(url.lastPathComponent)
            try fm.moveItem(at: url, to: target)
            try fm.createSymbolicLink(at: url, withDestinationURL: target)
            expectClosed(card)
            try fm.removeItem(at: url)
            try fm.moveItem(at: target, to: url)
        }
        let corrupt = Data("{".utf8)
        try corrupt.write(to: reviews)
        expectClosed(card)
        #expect(try Data(contentsOf: reviews) == corrupt)
    }

    @Test func sameClipWithRenumberedEmbeddingStaysReviewed() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try state([utterance(4, 1, "Лира", talk: "Миро")])
        let first = try #require(VoiceReview.cards(in: session).first)
        try VoiceReview.save(.correct, for: first)
        try state([utterance(4, 0, "Лира", talk: "Миро")])
        #expect(VoiceReview.cards(in: session).isEmpty)
    }
}

extension VoiceReviewTests {
    @Test func mixedOffersNonoverlappingReplacementAndUndoRestoresOriginal() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try #require(VoiceReview.cards(in: session).first)
        let replacement = try VoiceReview.save(.mixed, for: first)
        let other = try #require(replacement)
        #expect(other.start == 0)
        #expect(VoiceReview.cards(in: session).map(\.start) == [8, 0, 12, 16])
        let raw = try Data(contentsOf: reviews)
        let answers = try #require(try JSONSerialization.jsonObject(with: raw) as? [[String: Any]])
        #expect(answers.first?["verdict"] as? String == "mixed")
        #expect(answers.first?["name"] == nil)
        #expect(!VoiceReview.valid(first))
        #expect(throws: (any Error).self) { try VoiceReview.save(.correct, for: first) }
        try VoiceReview.save(.correct, for: other)
        #expect(VoiceReview.cards(in: session).map(\.start) == [8, 12, 16])
        try VoiceReview.undo(other)
        try VoiceReview.undo(first)
        #expect(VoiceReview.cards(in: session).first == first)
        #expect(VoiceReview.valid(other))
    }

    @Test func liveUnknownMixedAvoidsOverlappingClipsAndSurvivesFinalization() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let rows = [utterance(1, 0, "Speaker 1"), utterance(4, 1, "Speaker 1"),
                    utterance(6, 2, "Speaker 2"), utterance(8, 3, "Speaker 3")]
        try state(rows, status: "recording")
        let first = try #require(VoiceReview.liveCards(in: session).first { $0.start == 4 })
        let replacement = try VoiceReview.save(.mixed, for: first)
        #expect(replacement == nil)
        #expect(VoiceReview.liveCards(in: session).map(\.start) == [8])
        try state(rows)
        #expect(VoiceReview.cards(in: session).map(\.start) == [8])
    }

    @Test func cleanPreferredAndPossibleMixIsOnlyAHint() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        var suspect = utterance(4, 1, "Лира", talk: "Миро")
        suspect["possible_mix"] = true
        try state([suspect, utterance(0, 0, "Лира")])
        #expect(VoiceReview.cards(in: session).first?.start == 0)
        try state([suspect])
        let only = try #require(VoiceReview.cards(in: session).first)
        #expect(only.possibleMix)
        try VoiceReview.save(.correct, for: only)
        #expect(VoiceReview.cards(in: session).isEmpty)
        try state([utterance(8, 2, "Несколько голосов")])
        let unknown = try #require(VoiceReview.cards(in: session).first)
        #expect(unknown.proposed == nil)
        #expect(!unknown.choices.contains("Несколько голосов"))
        #expect(throws: (any Error).self) { try VoiceReview.save(.named("Несколько голосов"), for: unknown) }
    }
}

extension VoiceReviewTests {
    @Test func previouslyReviewedAlternativeDoesNotHideFreshReplacement() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let initial = utterance(0, 0, "Speaker 1", talk: "Лира")
        try state([initial], status: "recording")
        let heard = try #require(VoiceReview.liveCards(in: session).first)
        try VoiceReview.save(.skip, for: heard)
        let rows = [initial, utterance(4, 1, "Лира", talk: "Миро"), utterance(8, 2, "Лира"),
                    utterance(12, 3, "Лира")]
        try JSONSerialization.data(withJSONObject: [
            "status": "finalized", "speaker_of_emb": [0, 0, 0, 0], "records": rows
        ]).write(to: session.stateURL)
        let first = try #require(VoiceReview.cards(in: session).first)
        #expect(first.start == 4)
        let next = try VoiceReview.save(.mixed, for: first)
        let alternative = try #require(next)
        #expect(alternative.start == 8)
        try VoiceReview.save(.correct, for: alternative)
        let rest = VoiceReview.cards(in: session)
        #expect(rest.map(\.start) == [12])
        try VoiceReview.save(.skip, for: #require(rest.first))
        #expect(VoiceReview.cards(in: session).isEmpty)
    }
}

extension VoiceReviewTests {
    @Test func unresolvedSpeechDoesNotBecomeACardOrHideCleanAlternative() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        var unsafe = utterance(4, 1, "Лира", talk: "Миро")
        unsafe["voice_uncertain"] = true
        let clean = utterance(0, 0, "Лира")
        let overlap = utterance(7, 2, "Рута")
        let adjacent = utterance(8, 3, "Миро")
        var microphone = utterance(1, 0, "Me", channel: "mic")
        microphone["voice_uncertain"] = true
        try state([overlap, adjacent, microphone, unsafe, clean])
        let cards = VoiceReview.cards(in: session)
        #expect(cards.map(\.start) == [0, 8])
        try state([unsafe])
        #expect(VoiceReview.cards(in: session).isEmpty)
    }

    @Test func uncertaintyInvalidatesLiveCardEvenWithoutAnEmbeddingOfItsOwn() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let known = utterance(0, 0, "Speaker 1", talk: "Миро")
        try state([known], status: "recording")
        let card = try #require(VoiceReview.liveCards(in: session).first)
        var noise = utterance(3, nil, "Me", duration: 1, text: nil)
        noise["voice_uncertain"] = true
        try state([known, noise], status: "recording")
        expectClosed(card)
        #expect(!FileManager.default.fileExists(atPath: reviews.path))
    }
}

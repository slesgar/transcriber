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

    @Test func selectsConflictsAndUnidentifiedVoicesAcrossDistinctClusters() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let cards = VoiceReview.cards(in: session)
        #expect(cards.map(\.start) == [4, 8, 12])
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
        try #require(cards.count == 3)
        try VoiceReview.save(.correct, for: cards[0])
        try VoiceReview.save(.named(" Миро "), for: cards[1])
        try VoiceReview.save(.skip, for: cards[2])
        let reopened = try #require(SessionStore(root: root).open(id: session.id))
        #expect(VoiceReview.cards(in: reopened).isEmpty)
        let data = try Data(contentsOf: reviews)
        let answers = try #require(try JSONSerialization.jsonObject(with: data) as? [[String: Any]])
        #expect(answers.map { $0["verdict"] as? String } == ["correct", "named", "skip"])
        #expect(answers.map { $0["name"] as? String } == ["Лира", "Миро", nil])
        #expect(answers.map { $0["emb"] as? Int } == [1, 2, 3])
        #expect(answers.first?["suggested"] as? String == "Лира")
        #expect(!String(decoding: data, as: UTF8.self).contains("Пример"))
        #expect(data.count < 2_000)
        try VoiceReview.undo(cards[0])
        #expect(VoiceReview.cards(in: reopened) == [cards[0]])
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

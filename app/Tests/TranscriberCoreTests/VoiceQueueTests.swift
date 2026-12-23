import Foundation
import Testing
import TranscriberCore
@testable import Transcriber

@Suite("Проверка из меню")
struct VoiceQueueTests {
    @Test func skipsPrivateAndReviewedSessions() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SessionStore(root: root)
        let now = Date()
        func fixture(_ offset: TimeInterval, hidden: Bool) throws -> SessionDir {
            let session = try store.create(app: "manual", title: "Разговор", participants: [],
                                           now: now.addingTimeInterval(offset), private: hidden)
            let json = #"{"status":"finalized","records":[{"start":0,"end":4,"speaker":"Мира","channel":"sys","emb":0,"text":"Тест"}],"speaker_of_emb":[0]}"#
            try Data(json.utf8).write(to: session.stateURL)
            try Data(repeating: 0, count: 128_000).write(to: session.sysURL)
            return session
        }
        let first = try fixture(-120, hidden: false)
        let last = try fixture(-60, hidden: false)
        _ = try fixture(0, hidden: true)
        let card = try #require(VoiceReviewCoordinator.recent(in: root).first)
        #expect(card.session.id == last.id)
        try VoiceReview.save(.correct, for: card)
        let remaining = try #require(VoiceReviewCoordinator.recent(in: root).first)
        #expect(remaining.session.id == first.id)
        try VoiceReview.save(.skip, for: remaining)
        #expect(VoiceReviewCoordinator.recent(in: root).isEmpty)
    }
}

@Test func reviewSwipeFollowsFingersAndNeedsFocus() {
    let decide = VoiceReviewWindow.swipeAnswer
    #expect(decide(160, 0, 448, true, true) == true)
    #expect(decide(-160, 0, 448, false, true) == true)
    #expect(decide(-160, 0, 448, true, true) == false)
    #expect(decide(160, 0, 448, false, true) == false)
    #expect(decide(160, 0, 448, true, false) == nil)
    #expect(decide(160, 150, 448, true, true) == nil)
    #expect(decide(12, 0, 448, true, true) == nil)
}

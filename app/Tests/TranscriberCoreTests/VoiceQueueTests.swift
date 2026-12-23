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
        let remaining = try #require(VoiceReviewCoordinator.recent(in: root, startingWith: last).first)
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

import AppKit

@MainActor
@Test func reviewContinuesAfterEditingAndWaitsForSpeech() throws {
    _ = NSApplication.shared
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let participant = "Александра Константиновна Морозова"
    let dir = try SessionStore(root: root).create(app: "manual", title: "Планы на неделю", participants: [participant])
    let records: [[String: Any]] = (0..<5).map {
        ["start": $0 * 4, "end": $0 * 4 + 4, "speaker": "Мира", "talk": "Мира", "emb": $0,
         "channel": "sys", "text": "Давайте сначала обсудим планы на следующую неделю, потом перейдём к остальным вопросам."]
    }
    try JSONSerialization.data(withJSONObject: [
        "status": "recording", "records": records, "speaker_of_emb": [0, 0, 0, 0, 0]
    ]).write(to: dir.stateURL)
    try Data(repeating: 0, count: 640_000).write(to: dir.sysURL)
    let review = VoiceReviewWindow()
    let panel = review.prepare([], live: dir)
    defer { review.close() }
    #expect(review.needsCards)
    let cards = VoiceReview.liveCards(in: dir)
    try #require(cards.count == 5)
    review.append(cards)
    func controls() -> [NSView] {
        let views = panel.contentView?.subviews ?? []
        return views + views.flatMap(\.subviews)
    }
    func press(_ part: String) throws {
        let button = try #require(controls().compactMap { $0 as? NSButton }.first { $0.title.contains(part) })
        button.performClick(nil)
    }
    try press("Неправильно")
    let combo = try #require(controls().compactMap { $0 as? NSComboBox }.first)
    combo.selectItem(at: 0)
    #expect(combo.stringValue == participant)
    let save = try #require(controls().compactMap { $0 as? NSButton }.first { $0.title == "Сохранить" })
    #expect(combo.frame.maxY < save.frame.minY)
    #expect(combo.frame.width == save.frame.width)
    #expect(combo.frame.minX == save.frame.minX)
    #expect(combo.frame.height > 0)
    try press("Сохранить")
    try press("Несколько голосов")
    try press("Отменить")
    try press("Несколько голосов")
    for _ in 0..<3 { try press("Пропустить") }
    #expect(review.needsCards)
    #expect(VoiceReview.liveCards(in: dir).isEmpty)
    #expect(review.window === panel)
    review.close()
    review.append(cards)
    #expect(review.window == nil)
}

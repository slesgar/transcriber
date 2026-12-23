import Foundation
import Testing
import TranscriberCore
@testable import Transcriber

@Suite("Проверка голосов во время записи")
struct LiveReviewControlsTests {
    @Test func reviewRequiresPublicRecordingEvenIfPrivacyChangesWhileMenuIsOpen() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SessionStore(root: root)
        let now = Date()
        let session = try store.create(app: "manual", title: "Запись", participants: [],
                                       now: now, private: false)
        let hidden = try store.create(app: "manual", title: "Запись", participants: [],
                                      now: now.addingTimeInterval(60), private: true)
        var reviews = 0
        let handler = { reviews += 1 }
        #expect(FloatingButton.reviewAction(for: nil, private: false, handler: handler) == nil)
        #expect(FloatingButton.reviewAction(for: session, private: true, handler: handler) == nil)
        #expect(FloatingButton.reviewAction(for: hidden, private: false, handler: handler) == nil)
        let review = try #require(FloatingButton.reviewAction(for: session, private: false, handler: handler))
        review()
        #expect(reviews == 1)
        let privateMetadata = try Data(contentsOf: hidden.stateURL.deletingLastPathComponent().appendingPathComponent("meta.json"))
        try privateMetadata.write(to: session.stateURL.deletingLastPathComponent().appendingPathComponent("meta.json"))
        review()
        #expect(reviews == 1)
    }
}

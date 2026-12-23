import Foundation
import Testing
import TranscriberCore
import UserNotifications
@testable import Transcriber

@Suite("Тихое напоминание о голосах")
struct VoiceReminderTests {
    @Test func neverIncludesMeetingDetailsOrSound() {
        let request = VoiceReminder.request()
        #expect(request.content.sound == nil)
        #expect(request.content.userInfo.isEmpty)
        #expect(request.content.categoryIdentifier == VoiceReminder.category.identifier)
        #expect(request.content.title == "Проверить голоса?")
        #expect(VoiceReminder.category.actions.contains { $0.title == "Больше не показывать" })
    }

    @Test func notificationOnlyOpensOnExplicitAction() {
        let action = VoiceReminder.intent
        #expect(action(UNNotificationDefaultActionIdentifier) == .open)
        #expect(action(UNNotificationDismissActionIdentifier) == .ignore)
        #expect(action("unexpected") == .ignore)
        #expect(action(VoiceReminder.category.actions[0].identifier) == .open)
        #expect(action(VoiceReminder.category.actions[1].identifier) == .mute)
    }

    @Test func currentMeetingHasPriorityAndPrivateDisablesManualReview() {
        #expect(StatusItem.canReview(recording: true, isPrivate: false, loading: false))
        #expect(!StatusItem.canReview(recording: true, isPrivate: true, loading: false))
        #expect(!StatusItem.canReview(recording: false, isPrivate: false, loading: true))
        #expect(StatusItem.canReview(recording: false, isPrivate: false, loading: false))
    }
}


extension VoiceReminderTests {
    @Test func trayDoesNotFallBackToOlderMeetingWhileWorkerFinishes() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let dir = try SessionStore(root: root).create(app: "test", title: "", participants: [])
        #expect(VoiceReviewCoordinator.isProcessing(dir))
        try Data(#"{"status":"recording"}"#.utf8).write(to: dir.stateURL)
        #expect(VoiceReviewCoordinator.isProcessing(dir))
        try Data(#"{"status":"finalized"}"#.utf8).write(to: dir.stateURL)
        #expect(!VoiceReviewCoordinator.isProcessing(dir))
    }
}

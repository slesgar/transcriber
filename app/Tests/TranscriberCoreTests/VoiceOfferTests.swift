import Foundation
import Testing
@testable import TranscriberCore

@Suite("Предложение проверить голоса")
struct VoiceOfferTests {
    private let a = SessionDir(url: URL(fileURLWithPath: "/tmp/recording-a"))
    private let b = SessionDir(url: URL(fileURLWithPath: "/tmp/recording-b"))

    @Test func waitsUntilReadyAndOffersOnce() throws {
        var policy = VoiceOffer()
        policy.enqueue(a)
        let busy = policy.begin(available: false)
        #expect(busy == nil)
        let pending = policy.begin(available: true)
        let first = try #require(pending)
        let inFlight = policy.begin(available: true)
        #expect(inFlight == nil)
        let partial = policy.finish(first, finalized: false, hasCards: false, available: true)
        #expect(!partial)
        let retry = policy.begin(available: true)
        let next = try #require(retry)
        let invited = policy.finish(next, finalized: true, hasCards: true, available: true)
        #expect(invited)
        let complete = policy.begin(available: true)
        #expect(complete == nil)
    }

    @Test func newCallsInvalidateInFlightChecks() throws {
        var policy = VoiceOffer()
        policy.enqueue(a)
        let old = policy.begin(available: true)
        let first = try #require(old)
        policy.cancel()
        policy.enqueue(b)
        let replacement = policy.begin(available: true)
        let second = try #require(replacement)
        let stale = policy.finish(first, finalized: true, hasCards: true, available: true)
        #expect(!stale)
        let accepted = policy.finish(second, finalized: true, hasCards: true, available: true)
        #expect(accepted)
    }

    @Test func noCardsAndInterruptedPrompts() throws {
        var policy = VoiceOffer()
        policy.enqueue(a)
        let empty = policy.begin(available: true)
        let lastEmpty = try #require(empty)
        let offered = policy.finish(lastEmpty, finalized: true, hasCards: false, available: true)
        #expect(!offered)
        let consumed = policy.begin(available: true)
        #expect(consumed == nil)
        policy.enqueue(b)
        let check = policy.begin(available: true)
        let deferredCheck = try #require(check)
        let deferred = policy.finish(deferredCheck, finalized: true, hasCards: true, available: false)
        #expect(!deferred)
        let nextSession = policy.begin(available: true)
        #expect(nextSession?.session == b)
    }
}

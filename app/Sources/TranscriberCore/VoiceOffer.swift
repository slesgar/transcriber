import Foundation

/// One pending invitation. A late worker response must never reopen a card over a new call.
public struct VoiceOffer {
    public struct Check: Equatable {
        public let session: SessionDir
        fileprivate let token: UUID
    }

    private var pending: SessionDir?
    private var checking: Check?

    public init() {}

    public mutating func enqueue(_ session: SessionDir) {
        pending = session
        checking = nil
    }

    public mutating func cancel() {
        pending = nil
        checking = nil
    }

    public mutating func begin(available: Bool) -> Check? {
        guard available, let session = pending, checking == nil else { return nil }
        let check = Check(session: session, token: UUID())
        checking = check
        return check
    }

    public mutating func finish(_ check: Check, finalized: Bool, hasCards: Bool, available: Bool) -> Bool {
        guard checking == check else { return false }
        checking = nil
        guard finalized, available else { return false }
        pending = nil
        return hasCards
    }
}

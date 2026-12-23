import AppKit
import TranscriberCore

/// No playback or meeting details in a notification. The review itself requires a click.
final class VoiceReviewCoordinator {
    // Give up after the same idle interval as the recording watchdog.
    private static let invitationLifetime = AppDelegate.silenceStopAfter
    private let reminder = VoiceReminder()
    var onNotice: (String?) -> Void = { _ in }
    var onOffers: (Bool) -> Void = { _ in }

    private var refill: UUID?

    init() {
        review.onEmpty = { [weak self] in self?.loadMore() }
        review.onClose = { [weak self] in self?.refill = nil }
    }

    private func loadMore() {
        guard review.needsCards, refill == nil else { return }
        let live = review.liveSession
        let finishing = review.finishing
        let token = UUID()
        refill = token
        queue.async { [weak self] in
            let pending = finishing.map(Self.isProcessing) == true
            let more: [VoiceCard]
            if let live { more = VoiceReview.liveCards(in: live) }
            else if pending { more = [] }
            else { more = Self.recent(in: AppPaths.sessions, startingWith: finishing,
                                      goal: VoiceReview.reviewGoal(config: AppPaths.workerConfig)) }
            DispatchQueue.main.async {
                guard let self, self.refill == token else { return }
                self.refill = nil
                if !pending { self.review.append(more) }
            }
        }
    }

    func install() {
        reminder.onMute = { [weak self] in self?.muted = true }
        reminder.install()
    }
    private let review = VoiceReviewWindow()
    private let queue = DispatchQueue(label: "transcriber.voice-review", qos: .userInitiated)
    private var offer = VoiceOffer()
    private var request: UUID?
    private var waitingSince: Date?
    private var lastStop: (session: SessionDir, date: Date)?
    var available: () -> Bool = { false }
    var onLoading: (Bool) -> Void = { _ in }
    static let muteKey = "muteVoiceReviewOffers"
    var muted: Bool {
        get { UserDefaults.standard.bool(forKey: Self.muteKey) }
        set {
            UserDefaults.standard.set(newValue, forKey: Self.muteKey)
            if newValue { cancelOffer() }
            onOffers(!newValue)
        }
    }

    private func cancelOffer() {
        offer.cancel()
        waitingSince = nil
        reminder.cancel()
        onNotice(nil)
    }

    func interrupt() {
        cancelOffer()
        lastStop = nil
        request = nil
        onLoading(false)
        review.close()
    }

    func afterRecording(_ dir: SessionDir) {
        if review.liveSession == dir {
            refill = nil
            review.finishRecording(dir)
            return
        }
        interrupt()
        lastStop = (dir, Date())
        guard !muted else { return }
        waitingSince = Date()
        offer.enqueue(dir)
    }

    /// The worker finalizes asynchronously. Abandon stalled sessions instead of waking forever.
    func tick() {
        loadMore()
        guard let since = waitingSince else { return }
        guard Date().timeIntervalSince(since) < Self.invitationLifetime else {
            cancelOffer()
            return
        }
        guard let check = offer.begin(available: canOffer) else { return }
        queue.async { [weak self] in
            let dir = check.session
            let hidden = dir.isPrivate()
            let done = hidden || dir.status() == "finalized"
            let cards = done && !hidden ? VoiceReview.cards(in: dir) : []
            DispatchQueue.main.async {
                guard let self else { return }
                let allowed = self.canOffer
                let show = self.offer.finish(check, finalized: done, hasCards: !cards.isEmpty, available: allowed)
                if show {
                    self.waitingSince = nil
                    self.invite(dir)
                } else if done && allowed && self.waitingSince == since {
                    self.waitingSince = nil
                }
            }
        }
    }

    private var canOffer: Bool { available() && review.window == nil && request == nil }

    private func invite(_ dir: SessionDir) {
        onNotice("Проверить голоса?")
        reminder.post { [weak self] in
            guard let self, self.canOffer, !self.muted else { return }
            self.open(session: dir)
        }
    }

    func open(session: SessionDir? = nil, live: Bool = false) {
        guard !live || session != nil else { return }
        if let window = review.window, !live || review.liveSession == session {
            NSApp.activate()
            window.makeKeyAndOrderFront(nil)
            return
        }
        if live { review.close() }
        guard request == nil else { return }
        // A click just after Stop should not open a different meeting or suppress the offer.
        let pending = lastStop.flatMap {
            Date().timeIntervalSince($0.date) < Self.invitationLifetime ? $0.session : nil
        }
        let target = session ?? pending
        let token = UUID()
        request = token
        onLoading(true)
        queue.async { [weak self] in
            let processing = !live && target.map(Self.isProcessing) == true
            let cards: [VoiceCard]
            if processing { cards = [] }
            else if live, let target { cards = VoiceReview.liveCards(in: target) }
            else { cards = Self.recent(in: AppPaths.sessions, startingWith: target,
                                      goal: VoiceReview.reviewGoal(config: AppPaths.workerConfig)) }
            let waitForSpeech = live && target.map(VoiceReview.permitsReview) == true
            DispatchQueue.main.async {
                guard let self, self.request == token else { return }
                self.request = nil
                self.onLoading(false)
                if processing {
                    self.onNotice("Идёт обработка встречи")
                    return
                }
                self.cancelOffer()
                self.lastStop = nil
                if !cards.isEmpty || waitForSpeech { self.review.show(cards, live: live ? target : nil) }
                else { self.onNotice(live ? "Пока нет новых реплик" : "Нет голосов для проверки") }
            }
        }
    }

    static func isProcessing(_ dir: SessionDir) -> Bool {
        !dir.isPrivate() && dir.status() != "finalized"
    }

    static func recent(in root: URL, startingWith session: SessionDir? = nil, goal: Int = 3) -> [VoiceCard] {
        if let session {
            guard VoiceReview.permitsReview(session), session.status() == "finalized" else { return [] }
        }
        let dirs = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil,
                                                                  options: .skipsHiddenFiles)) ?? []
        var sessions = session.map { [$0] } ?? []
        for url in dirs.sorted(by: {
            $0.lastPathComponent.compare($1.lastPathComponent, options: .numeric) == .orderedDescending
        }) {
            guard url.lastPathComponent.range(of: #"^\d{4}-\d{2}-\d{2}-\d{4}(-\d+)?$"#,
                                              options: .regularExpression) != nil else { continue }
            let dir = SessionDir(url: url)
            guard dir.id != session?.id, VoiceReview.permitsReview(dir),
                  FileManager.default.fileExists(atPath: dir.sysURL.path) else { continue }
            sessions.append(dir)
        }
        return VoiceReview.archiveRound(sessions, startingWith: session, goal: goal)
    }
}

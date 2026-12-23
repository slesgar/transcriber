import AppKit
import TranscriberCore

/// No playback or meeting details in a notification. The review itself requires a click.
final class VoiceReviewCoordinator {
    // Give up after the same idle interval as the recording watchdog.
    private static let invitationLifetime = AppDelegate.silenceStopAfter
    private let prompt = PromptPanel()
    private let review = VoiceReviewWindow()
    private let queue = DispatchQueue(label: "transcriber.voice-review", qos: .userInitiated)
    private var offer = VoiceOffer()
    private var request: UUID?
    private var waitingSince: Date?
    var available: () -> Bool = { false }
    var onLoading: (Bool) -> Void = { _ in }
    static let muteKey = "muteVoiceReviewOffers"
    var muted: Bool {
        get { UserDefaults.standard.bool(forKey: Self.muteKey) }
        set {
            UserDefaults.standard.set(newValue, forKey: Self.muteKey)
            if newValue { cancelOffer() }
        }
    }

    private func cancelOffer() {
        offer.cancel()
        waitingSince = nil
        prompt.dismiss(animated: false)
    }

    func interrupt() {
        cancelOffer()
        request = nil
        onLoading(false)
        review.close()
    }

    func afterRecording(_ dir: SessionDir) {
        guard !muted else { return }
        waitingSince = Date()
        offer.enqueue(dir)
    }

    /// The worker finalizes asynchronously. Abandon stalled sessions instead of waking forever.
    func tick() {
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
        let spec = PromptPanel.Spec(symbol: "waveform.badge.magnifyingglass", tint: .systemIndigo,
                                    title: "Проверить голоса?",
                                    subtitle: "Послушай короткие фрагменты и уточни, кто говорил.",
                                    primary: "Проверить", secondary: "Позже", timeout: PromptTimeouts.meeting)
        prompt.show(spec, onPrimary: { [weak self] in
            guard let self, self.canOffer else { return }
            self.open(session: dir)
        }, onSecondary: {})
    }

    func open(session: SessionDir? = nil) {
        cancelOffer()
        if let window = review.window {
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            return
        }
        guard request == nil else { return }
        let token = UUID()
        request = token
        onLoading(true)
        queue.async { [weak self] in
            let cards = session.map { VoiceReview.cards(in: $0) } ?? Self.recent(in: AppPaths.sessions)
            DispatchQueue.main.async {
                guard let self, self.request == token else { return }
                self.request = nil
                self.onLoading(false)
                if !cards.isEmpty { self.review.show(cards) }
                else { Self.emptyNotice() }
            }
        }
    }

    static func recent(in root: URL) -> [VoiceCard] {
        let dirs = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil,
                                                                  options: .skipsHiddenFiles)) ?? []
        for url in dirs.sorted(by: {
            $0.lastPathComponent.compare($1.lastPathComponent, options: .numeric) == .orderedDescending
        }) {
            guard url.lastPathComponent.range(of: #"^\d{4}-\d{2}-\d{2}-\d{4}(-\d+)?$"#,
                                              options: .regularExpression) != nil else { continue }
            let dir = SessionDir(url: url)
            guard FileManager.default.fileExists(atPath: dir.sysURL.path) else { continue }
            let cards = VoiceReview.cards(in: dir)
            if !cards.isEmpty { return cards }
        }
        return []
    }

    static func emptyNotice() {
        let alert = NSAlert()
        alert.messageText = "Нет голосов для проверки"
        alert.informativeText = "Нужна завершённая неприватная встреча с сохранённым звуком и подходящими репликами. Уже проверенные карточки больше не показываются."
        alert.addButton(withTitle: "Понятно")
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }
}

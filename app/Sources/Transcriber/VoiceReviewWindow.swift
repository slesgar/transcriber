import AppKit
import AVFoundation
import TranscriberCore

/// Ответ сохраняется до смены карточки. В режиме исправления можно вернуться к
/// исходной подписи, пока новое имя или отказ ещё не отправлены.
final class VoiceReviewWindow: NSObject, NSWindowDelegate {
    var onClose: (() -> Void)?
    var onEmpty: (() -> Void)?
    private(set) var liveSession: SessionDir?
    private(set) var finishing: SessionDir?
    private var exhausted = false
    var needsCards: Bool { window != nil && current == nil && !exhausted }

    func finishRecording(_ session: SessionDir) {
        stop()
        liveSession = nil
        finishing = session
        // После STOP воркер меняет подписи. Сохранённые ответы остаются на диске.
        cards.removeAll()
        previousQueue.removeAll()
        index = 0
        render()
    }

    func append(_ more: [VoiceCard]) {
        guard needsCards else { return }
        finishing = nil
        if more.isEmpty && liveSession != nil { return }
        exhausted = more.isEmpty
        cards.append(contentsOf: more)
        render()
    }
    private(set) var window: NSWindow?
    private var cards = [VoiceCard]()
    private var index = 0
    private var previousQueue: [Int: [VoiceCard]] = [:]
    private var correcting = false
    private var current: VoiceCard? { index < cards.count ? cards[index] : nil }
    private var player: AVAudioPlayer?
    private var timer: Timer?
    private var privacyTimer: Timer?
    private let playback = NSProgressIndicator()
    private let play = NSButton()
    private let clock = NSTextField(labelWithString: "")
    private let message = NSTextField(labelWithString: "")
    private let name = NSComboBox()

    func show(_ cards: [VoiceCard], live: SessionDir? = nil) {
        let panel = prepare(cards, live: live)
        panel.center()
        NSApp.activate()
        panel.makeKeyAndOrderFront(nil)
    }

    func prepare(_ cards: [VoiceCard], live: SessionDir? = nil) -> NSWindow {
        liveSession = live
        finishing = nil
        exhausted = false
        self.cards = cards
        index = 0
        previousQueue.removeAll()
        let panel = (window as? ReviewPanel) ?? ReviewPanel(
            contentRect: NSRect(x: 0, y: 0, width: 448, height: 448),
            styleMask: [.titled, .closable], backing: .buffered, defer: false)
        panel.title = "Проверка голосов"
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        panel.sharingType = .none
        panel.isReleasedWhenClosed = false
        panel.delegate = self
        panel.review = self
        window = panel
        render()
        privacyTimer?.invalidate()
        let check = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            guard let self, let session = self.current?.session ?? self.liveSession ?? self.finishing ?? self.cards.last?.session else { return }
            if !VoiceReview.permitsReview(session) { self.close() }
        }
        RunLoop.main.add(check, forMode: .common)
        privacyTimer = check
        return panel
    }

    @objc func close() { window?.close() }

    func windowWillClose(_ notification: Notification) {
        stop()
        privacyTimer?.invalidate()
        privacyTimer = nil
        window = nil
        liveSession = nil
        finishing = nil
        cards.removeAll()
        index = 0
        previousQueue.removeAll()
        name.removeAllItems()
        name.stringValue = ""
        onClose?()
    }

    func windowDidResignKey(_ notification: Notification) {
        (window as? ReviewPanel)?.resetGesture()
        stop()
    }

    func windowDidBecomeKey(_ notification: Notification) {
        if let card = current, !VoiceReview.valid(card) { render() }
    }

    // MARK: - Ответы

    @objc private func correct() { save(.correct) }
    @objc private func reject() { save(.wrong) }
    @objc private func mixed() { save(.mixed) }
    @objc private func skip() { save(.skip) }
    @objc private func changeName() { render(edit: true) }
    @objc private func back() { render() }

    @objc private func submitName() {
        let value = name.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else {
            fail("Введи имя или пропусти карточку.")
            window?.makeFirstResponder(name)
            return
        }
        save(value == current?.proposed ? .correct : .named(value))
    }

    private func save(_ answer: VoiceAnswer) {
        guard let card = current else { return }
        stop()
        guard VoiceReview.valid(card) else { render(); return }
        do {
            let next = try VoiceReview.save(answer, for: card)
            if answer == .mixed && card.live {
                // Пересекающиеся карточки могут исчезнуть из очереди до отмены.
                previousQueue[index] = Array(cards.dropFirst(index + 1))
                if let next {
                    cards.removeSubrange((index + 1)...)
                    cards.append(next)
                    cards.append(contentsOf: previousQueue[index, default: []].filter {
                        $0.session != next.session || $0.start != next.start || $0.end != next.end
                    })
                }
            }
            index += 1
            render(direction: answer == .wrong ? -1 : 1)
        } catch {
            if VoiceReview.valid(card) { fail("Ответ не сохранён. Попробуй ещё раз.") }
            else { render() }
        }
    }

    @objc private func undo() {
        guard index > 0 else { return }
        stop()
        do {
            try VoiceReview.undo(cards[index - 1])
            exhausted = false
            index -= 1
            if let tail = previousQueue.removeValue(forKey: index) {
                cards.replaceSubrange((index + 1)..., with: tail)
            }
            render(direction: -1)
        } catch {
            fail("Не удалось отменить ответ. Попробуй ещё раз.")
        }
    }

    private func fail(_ text: String) {
        message.stringValue = text
        message.textColor = .systemRed
        NSAccessibility.post(element: message, notification: .valueChanged)
    }

    // MARK: - Проигрывается только по запросу, без временного файла

    @objc private func toggleAudio() {
        guard let card = current else { return }
        if player != nil { stop(); return }
        guard VoiceReview.valid(card) else { render(); return }
        do {
            let audio = try AVAudioPlayer(data: VoiceReview.audio(card))
            guard audio.play() else { fail("Не удалось включить звук."); return }
            player = audio
            setPlayIcon("stop.circle.fill", "Остановить")
            message.stringValue = ""
            let tick = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in self?.updateAudio() }
            timer = tick
            RunLoop.main.add(tick, forMode: .common)
        } catch {
            if VoiceReview.valid(card) { fail("Отрывок недоступен. Можно пропустить карточку.") }
            else { render() }
        }
    }

    private func updateAudio() {
        guard let audio = player else { return }
        if !audio.isPlaying { stop(); return }
        playback.doubleValue = audio.currentTime / audio.duration
        clock.stringValue = duration(ceil(audio.duration - audio.currentTime))
    }

    private func stop() {
        timer?.invalidate()
        timer = nil
        guard let audio = player else { return }
        audio.stop()
        player = nil
        playback.doubleValue = 0
        clock.stringValue = duration(ceil(audio.duration))
        setPlayIcon("arrow.clockwise.circle.fill", "Повторить")
    }

    private func setPlayIcon(_ symbol: String, _ label: String) {
        play.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)?
            .withSymbolConfiguration(.init(pointSize: 40, weight: .medium))
        play.setAccessibilityLabel(label)
        play.toolTip = "\(label) (пробел)"
    }

    private func duration(_ seconds: Double) -> String {
        let s = Int(max(0, seconds))
        return String(format: "%d:%02d", s / 60, s % 60)
    }

    // MARK: - Карточка фиксированного размера

    private func render(edit: Bool = false, direction: CGFloat = 0) {
        guard let window else { return }
        stop()
        window.makeFirstResponder(nil)
        (window as? ReviewPanel)?.resetGesture()
        while let card = current, !VoiceReview.valid(card) { cards.remove(at: index) }
        correcting = edit && current?.proposed != nil
        let root = Plane(frame: window.contentLayoutRect)
        window.contentView = root
        let undoButton = button(root, "Отменить", #selector(undo), 16, 9, 108, 28)
        undoButton.image = NSImage(systemSymbolName: "arrow.uturn.backward", accessibilityDescription: nil)
        undoButton.imagePosition = .imageLeading
        undoButton.isEnabled = index > 0
        undoButton.toolTip = "Отменить последний ответ (⌘Z)"
        let count = min(index + 1, cards.count)
        let counter = label(root, "\(count) из \(cards.count)", 330, 15, 94, 18, 13, .medium)
        counter.alignment = .right
        counter.textColor = .secondaryLabelColor
        message.frame = NSRect(x: 12, y: 420, width: 424, height: 20)
        message.alignment = .center
        message.font = .systemFont(ofSize: 12)
        message.textColor = .secondaryLabelColor
        message.stringValue = ""
        root.addSubview(message)

        let face = CardFace(frame: NSRect(x: 20, y: 48, width: 408, height: 328))
        root.addSubview(face)
        guard let card = current else {
            let icon = NSImageView(frame: NSRect(x: 176, y: 48, width: 56, height: 56))
            icon.image = NSImage(systemSymbolName: "checkmark.circle.fill", accessibilityDescription: nil)
            icon.imageScaling = .scaleProportionallyUpOrDown
            icon.contentTintColor = .systemGreen
            face.addSubview(icon)
            let title = liveSession != nil ? "Жду новые реплики" :
                finishing != nil ? "Встреча обрабатывается" : exhausted ? "Готово" : "Ищу отрывки…"
            label(face, title, 12, 118, 384, 34, 24, .semibold)
            label(face, exhausted ? "Все доступные карточки просмотрены." : "Следующая карточка появится здесь.",
                  12, 158, 384, 22, 14).textColor = .secondaryLabelColor
            button(face, "Закрыть", #selector(close), 138, 208, 132, 34, .controlAccentColor)
            if needsCards { onEmpty?() }
            return
        }

        let mix = button(root, "Несколько голосов  ↑", #selector(mixed), 130, 9, 192, 28)
        mix.toolTip = "Исключить отрывок из обучения и по возможности предложить другой"
        mix.setAccessibilityLabel("В отрывке несколько голосов")
        mix.contentTintColor = card.possibleMix ? .systemOrange : .labelColor
        let meeting = label(face, "\(card.title)   ·   \(duration(card.start))", 20, 18, 368, 20, 13)
        meeting.lineBreakMode = .byTruncatingMiddle
        meeting.textColor = .secondaryLabelColor
        meeting.toolTip = meeting.stringValue
        let title = correcting ? "Кто говорит?" : card.proposed ?? "Кто говорит?"
        let speaker = label(face, title, 16, 44, 376, 36, 26, .bold)
        speaker.toolTip = title
        play.frame = NSRect(x: 24, y: 89, width: 50, height: 50)
        play.isBordered = false
        play.imagePosition = .imageOnly
        play.contentTintColor = .controlAccentColor
        play.target = self
        play.action = #selector(toggleAudio)
        setPlayIcon("play.circle.fill", "Прослушать")
        face.addSubview(play)
        playback.frame = NSRect(x: 88, y: 105, width: 240, height: 18)
        playback.isIndeterminate = false
        playback.maxValue = 1
        playback.doubleValue = 0
        playback.setAccessibilityLabel("Воспроизведение")
        face.addSubview(playback)
        clock.frame = NSRect(x: 332, y: 104, width: 46, height: 20)
        clock.font = .monospacedDigitSystemFont(ofSize: 14, weight: .medium)
        clock.alignment = .right
        clock.stringValue = duration(ceil(card.end - card.start))
        face.addSubview(clock)

        let selecting = correcting || card.proposed == nil
        let quote = label(face, card.text, 24, card.live ? 144 : 152, 360, selecting ? 55 : 92, 14)
        quote.textColor = .secondaryLabelColor
        quote.usesSingleLineMode = false
        quote.lineBreakMode = .byWordWrapping
        quote.cell?.truncatesLastVisibleLine = true
        quote.maximumNumberOfLines = selecting ? 3 : 5
        if card.live {
            label(face, "Слушай в наушниках, чтобы микрофон не записал звук.",
                  12, selecting ? 199 : 238, 384, 18, 12, .medium).textColor = .secondaryLabelColor
        }

        if selecting {
            name.controlSize = .regular
            name.font = .systemFont(ofSize: 14)
            name.alignment = .left
            let choices = card.choices.filter { $0 != card.proposed }
            name.placeholderString = choices.isEmpty ? "Введи имя" : "Введи или выбери имя"
            name.setAccessibilityLabel("Имя говорящего")
            name.removeAllItems()
            name.addItems(withObjectValues: choices)
            if name.indexOfSelectedItem >= 0 { name.deselectItem(at: name.indexOfSelectedItem) }
            name.stringValue = ""
            name.frame = NSRect(x: 24, y: 222, width: 360, height: 32)
            name.completes = true
            face.addSubview(name)
            button(face, "Сохранить", #selector(submitName), 24, 270, 360, 38, .controlAccentColor)
            if correcting {
                button(root, "Назад", #selector(back), 20, 383, 116, 30)
                button(root, "Не знаю", #selector(reject), 140, 383, 136, 30).toolTip = "Отклонить предложенное имя"
                message.stringValue = "«Не знаю» — отклонить имя без замены"
                window.makeFirstResponder(name)
            } else {
                message.stringValue = choices.isEmpty ? "Введи имя или пропусти карточку" : "Введи имя или выбери из списка"
            }
        } else {
            button(face, "←  Неправильно", #selector(changeName), 24, 266, 174, 42, .systemRed)
            button(face, "Правильно  →", #selector(correct), 210, 266, 174, 42, .systemGreen)
            message.stringValue = "Пробел — включить или остановить звук"
        }
        button(root, "Пропустить  ↓", #selector(skip), correcting ? 280 : 146, 383, correcting ? 148 : 156, 30)
        if card.possibleMix {
            message.stringValue = "Возможно, здесь говорят несколько человек"
            message.textColor = .labelColor
        }
        if !correcting { window.makeFirstResponder(nil) }
        if direction != 0, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let spring = CASpringAnimation(keyPath: "transform.translation.x")
            spring.fromValue = 26 * direction
            spring.toValue = 0
            spring.stiffness = 310
            spring.damping = 27
            spring.duration = spring.settlingDuration
            face.layer?.add(spring, forKey: "next")
        }
    }

    @discardableResult
    private func label(_ parent: NSView, _ text: String, _ x: CGFloat, _ y: CGFloat,
                       _ w: CGFloat, _ h: CGFloat, _ size: CGFloat, _ weight: NSFont.Weight = .regular) -> NSTextField {
        let field = NSTextField(labelWithString: text)
        field.frame = NSRect(x: x, y: y, width: w, height: h)
        field.font = .systemFont(ofSize: size, weight: weight)
        field.lineBreakMode = .byTruncatingTail
        field.alignment = .center
        parent.addSubview(field)
        return field
    }

    @discardableResult
    private func button(_ parent: NSView, _ title: String, _ action: Selector, _ x: CGFloat, _ y: CGFloat,
                        _ w: CGFloat, _ h: CGFloat, _ tint: NSColor? = nil) -> NSButton {
        let b = ActionButton(title: title, target: self, action: action)
        b.frame = NSRect(x: x, y: y, width: w, height: h)
        b.bezelStyle = .rounded
        b.isBordered = false
        b.tint = tint
        b.controlSize = tint == nil ? .regular : .large
        b.font = .systemFont(ofSize: tint == nil ? 13 : 14, weight: .medium)
        parent.addSubview(b)
        return b
    }

    private class Plane: NSView {
        override var isFlipped: Bool { true }

        override func draw(_ dirtyRect: NSRect) {
            NSColor.windowBackgroundColor.setFill()
            dirtyRect.fill()
        }
    }

    private final class ActionButton: NSButton {
        var tint: NSColor?

        override func draw(_ dirtyRect: NSRect) {
            if let tint {
                let path = NSBezierPath(roundedRect: bounds, xRadius: 11, yRadius: 11)
                tint.withAlphaComponent(isHighlighted ? 0.38 : 0.18).setFill()
                path.fill()
            }
            super.draw(dirtyRect)
        }
    }

    private final class CardFace: Plane {
        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
        }

        required init?(coder: NSCoder) { nil }

        override func draw(_ dirtyRect: NSRect) {
            let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 18, yRadius: 18)
            NSColor.controlBackgroundColor.setFill()
            path.fill()
            NSColor.separatorColor.setStroke()
            path.stroke()
        }
    }

    static func swipeAnswer(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat,
                            _ natural: Bool, _ focused: Bool) -> Bool? {
        guard focused, abs(x) > width / 4, abs(x) > 2 * abs(y) else { return nil }
        return natural ? x > 0 : x < 0
    }

    private final class ReviewPanel: NSWindow {
        weak var review: VoiceReviewWindow?
        private var distance: NSPoint?
        func resetGesture() { distance = nil }

        override func sendEvent(_ event: NSEvent) {
            guard isKeyWindow, NSApp.isActive, let r = review, !(firstResponder is NSTextView) else { return super.sendEvent(event) }
            if !r.correcting, r.current?.proposed != nil {
                if event.type == .swipe, event.deltaX != 0 {
                    if event.deltaX > 0 { r.changeName() } else { r.correct() }
                    return
                }
                // Трекпад с жестами двумя пальцами отдаёт прокрутку вместо swipe.
                // Учитываем только завершённый жест, без фазы инерции.
                if event.type == .scrollWheel, !event.phase.isEmpty {
                    if event.phase.contains(.cancelled) { resetGesture(); return }
                    if event.phase.contains(.began) { distance = .zero }
                    distance?.x += event.scrollingDeltaX
                    distance?.y += event.scrollingDeltaY
                    if event.phase.contains(.ended), let d = distance {
                        resetGesture()
                        if let yes = VoiceReviewWindow.swipeAnswer(d.x, d.y, frame.width,
                                                                  event.isDirectionInvertedFromDevice, isKeyWindow) {
                            if yes { r.correct() } else { r.changeName() }
                        }
                    }
                    return
                }
            }
            guard event.type == .keyDown, !event.isARepeat else { return super.sendEvent(event) }
            let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
            if flags == .command, event.charactersIgnoringModifiers == "z" { r.undo(); return }
            guard flags.isEmpty, r.current != nil else { return super.sendEvent(event) }
            switch event.specialKey {
            case .leftArrow where !r.correcting && r.current?.proposed != nil: r.changeName()
            case .rightArrow where !r.correcting && r.current?.proposed != nil: r.correct()
            case .upArrow: r.mixed()
            case .downArrow: r.skip()
            default:
                if event.characters == " " { r.toggleAudio() }
                else { super.sendEvent(event) }
            }
        }
    }
}

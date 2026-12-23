import Foundation

public struct VoiceCard: Equatable {
    public let session: SessionDir
    public let start: Double
    public let end: Double
    public let title: String
    public let proposed: String?
    public let choices: [String]
    public let text: String
    public let live: Bool
    public let possibleMix: Bool

    public init(session: SessionDir, start: Double, end: Double, title: String,
                proposed: String?, choices: [String], text: String, live: Bool = false, possibleMix: Bool = false) {
        self.session = session
        self.start = start
        self.end = end
        self.title = title
        self.proposed = proposed
        self.choices = choices
        self.text = text
        self.live = live
        self.possibleMix = possibleMix
    }
}

public enum VoiceAnswer: Equatable {
    case correct, wrong, skip, mixed, named(String)
}

public enum VoiceReview {
    private enum Failure: Error { case unavailable, invalidAnswer }
    private static let sampleRate = 16_000
    private static let writeLock = NSLock()

    private struct Meta: Decodable {
        let id: String
        let title: String?
        let participants: [String]?

        private enum Key: String, CodingKey { case id, title, participants, privacy = "private" }

        init(from decoder: Decoder) throws {
            let data = try decoder.container(keyedBy: Key.self)
            // У обычной записи приложение опускает ключ. Если он есть, допустимо только false.
            if data.contains(.privacy), try data.decode(Bool.self, forKey: .privacy) {
                throw Failure.unavailable
            }
            id = try data.decode(String.self, forKey: .id)
            title = try data.decodeIfPresent(String.self, forKey: .title)
            participants = try data.decodeIfPresent([String].self, forKey: .participants)
        }
    }

    private struct State: Decodable {
        let status: String
        let speaker_of_emb: [Int]
        let records: [Record]
    }

    private struct Record: Decodable {
        let channel: String
        let start, end: Double
        let speaker: String
        let text, talk: String?
        let possible_mix, voice_uncertain: Bool?
        let emb: Int?
    }

    private struct Decision: Codable {
        enum Verdict: String, Codable { case correct, wrong, skip, mixed, named }
        let session: String
        let start, end: Double
        let emb: Int
        let suggested: String?
        let verdict: Verdict
        let name: String?
        let reviewed_at: String

        func matches(_ item: Candidate) -> Bool {
            // The human judged the audio interval. Reprocessing can renumber its embedding.
            session == item.card.session.id && start == item.card.start && end == item.card.end
        }
    }

    private struct Candidate {
        let card: VoiceCard
        let emb: Int
        let cluster: Int
        let priority: Int
    }

    private static func name(_ raw: String?) -> String? {
        guard let value = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty, value != "Me", value != "Несколько голосов", value != "Голос не определён",
              value.range(of: #"^Speaker\s+\d+$"#, options: .regularExpression) == nil else { return nil }
        return value
    }

    // Короткая перебивка может не иметь своего отпечатка. Убираем также
    // пересекающиеся карточки, оставляя реплики с общей границей.
    private static func uncertainIndices(_ records: [Record]) -> Set<Int> {
        let unsafe = records.filter { $0.channel == "sys" && $0.voice_uncertain == true }
        guard !unsafe.isEmpty else { return [] }
        var excluded = Set(unsafe.compactMap(\.emb))
        let spans = unsafe.filter { $0.end > $0.start }.sorted { $0.start < $1.start }
        var i = 0
        for row in records.sorted(by: { $0.start < $1.start }) {
            guard row.channel == "sys", let emb = row.emb else { continue }
            while i < spans.count && spans[i].end <= row.start { i += 1 }
            if i == spans.count { break }
            if spans[i].start < row.end { excluded.insert(emb) }
        }
        return excluded
    }

    private static func candidates(_ session: SessionDir, meta: Meta, state: State,
                                   samples: Int, live: Bool) -> [Candidate] {
        let excluded = uncertainIndices(state.records)
        let records = state.records.filter {
            $0.channel == "sys" && $0.speaker != "Me" && $0.voice_uncertain != true &&
            !excluded.contains($0.emb ?? -1)
        }
        let names = (meta.participants ?? []) + records.flatMap { [$0.speaker, $0.talk] }.compactMap { $0 }
        let choices = Set(names.compactMap(name)).sorted()
        let title = meta.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return records.compactMap { record -> Candidate? in
            guard let emb = record.emb, state.speaker_of_emb.indices.contains(emb),
                  let text = record.text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty,
                  record.start >= 0, record.end <= Double(samples) / Double(sampleRate),
                  (3...10).contains(record.end - record.start) else { return nil }

            let talk = name(record.talk)
            let proposed = live ? talk : name(record.speaker)
            let conflict = proposed != nil && talk != nil && proposed != talk
            let card = VoiceCard(session: session, start: record.start, end: record.end,
                                 title: title.isEmpty ? session.id : title,
                                 proposed: proposed, choices: choices, text: text, live: live,
                                 possibleMix: record.possible_mix == true)
            return Candidate(card: card, emb: emb, cluster: state.speaker_of_emb[emb],
                             priority: conflict ? 0 : proposed == nil ? 1 : 2)
        }
    }

    private static func ordered(_ candidates: [Candidate], live: Bool) -> [Candidate] {
        candidates.sorted {
            if $0.card.possibleMix != $1.card.possibleMix { return !$0.card.possibleMix }
            if live { return $0.card.start > $1.card.start }
            return ($0.priority, $0.card.start) < ($1.priority, $1.card.start)
        }
    }

    private static func reviewURL(_ session: SessionDir) -> URL {
        session.url.appendingPathComponent("voice-review.json")
    }

    private static func fileSize(_ url: URL) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              let bytes = attributes[.size] as? Int else { throw Failure.unavailable }
        return bytes
    }

    private static func read<T: Decodable>(_ url: URL) throws -> T {
        _ = try fileSize(url)
        return try JSONDecoder().decode(T.self, from: Data(contentsOf: url))
    }

    /// Lightweight check for a visible window, including while another app has focus.
    public static func permitsReview(_ session: SessionDir) -> Bool {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: session.url.path),
              attributes[.type] as? FileAttributeType == .typeDirectory,
              let meta: Meta = try? read(session.metaURL) else { return false }
        return meta.id == session.id
    }

    private struct Snapshot {
        let items: [Candidate]
        var decisions: [Decision]

        init(_ session: SessionDir, live: Bool) throws {
            let attributes = try FileManager.default.attributesOfItem(atPath: session.url.path)
            guard attributes[.type] as? FileAttributeType == .typeDirectory else { throw Failure.unavailable }
            let meta: Meta = try read(session.metaURL)
            guard meta.id == session.id else { throw Failure.unavailable }
            let state: State = try read(session.stateURL)
            guard state.status == (live ? "recording" : "finalized") else { throw Failure.unavailable }
            if live {
                // STOP появляется раньше, чем воркер завершает обработку и меняет статус.
                do {
                    _ = try FileManager.default.attributesOfItem(atPath: session.stopURL.path)
                    throw Failure.unavailable
                } catch CocoaError.fileReadNoSuchFile {}
            }
            let bytes = try fileSize(session.sysURL)
            guard bytes.isMultiple(of: 2) else { throw Failure.unavailable }
            items = candidates(session, meta: meta, state: state, samples: bytes / 2, live: live)
            do {
                decisions = try read(reviewURL(session))
            } catch CocoaError.fileReadNoSuchFile {
                decisions = []
            }
        }

        func overlapsMix(_ card: VoiceCard) -> Bool {
            decisions.contains {
                $0.verdict == .mixed && $0.session == card.session.id && $0.start < card.end && $0.end > card.start
            }
        }

        // Сохраняем исходную тройку голосов. Только смешанный отрывок заменяем другим
        // из той же группы. Обычный ответ или пропуск не пополняет очередь.
        func selected(live: Bool) -> [Candidate] {
            let ranked = ordered(items, live: live)
            var seen = Set<Int>()
            let voices = ranked.filter { seen.insert($0.cluster).inserted }.prefix(3)
            return voices.compactMap { first in
                guard overlapsMix(first.card) else { return first }
                let group = ranked.filter { $0.cluster == first.cluster }
                // Оценённые до пометки отрывки не годятся на замену. Ответ после
                // пометки закрывает эту карточку, как и обычную.
                guard let marked = decisions.lastIndex(where: { decision in
                    decision.verdict == .mixed && decision.session == first.card.session.id &&
                    group.contains { decision.start < $0.card.end && decision.end > $0.card.start }
                }) else { return nil }
                return group.first { item in
                    !item.card.possibleMix && !overlapsMix(item.card) &&
                    !decisions[..<marked].contains { $0.matches(item) }
                }
            }
        }

        func current(_ card: VoiceCard, undo: Bool = false) throws -> Candidate {
            // При записи очередь и список участников растут, но показанная реплика остаётся доступна.
            if !undo && overlapsMix(card) { throw Failure.unavailable }
            let item = card.live ? items.first {
                $0.card.start == card.start && $0.card.end == card.end &&
                $0.card.proposed == card.proposed && $0.card.text == card.text
            } : (undo ? items : selected(live: false)).first { $0.card == card }
            guard let item else { throw Failure.unavailable }
            return item
        }
    }

    public static func cards(in session: SessionDir) -> [VoiceCard] {
        cards(in: session, live: false)
    }

    public static func liveCards(in session: SessionDir) -> [VoiceCard] {
        cards(in: session, live: true)
    }

    private static func cards(in session: SessionDir, live: Bool) -> [VoiceCard] {
        guard let snapshot = try? Snapshot(session, live: live) else { return [] }
        return snapshot.selected(live: live).filter { item in
            !snapshot.decisions.contains { $0.matches(item) }
        }.map(\.card)
    }

    public static func valid(_ card: VoiceCard) -> Bool {
        (try? Snapshot(card.session, live: card.live).current(card)) != nil
    }

    public static func audio(_ card: VoiceCard) throws -> Data {
        _ = try Snapshot(card.session, live: card.live).current(card)
        let handle = try FileHandle(forReadingFrom: card.session.sysURL)
        defer { try? handle.close() }
        let start = Int((card.start * Double(sampleRate)).rounded())
        let end = Int((card.end * Double(sampleRate)).rounded())
        let count = (end - start) * 2
        try handle.seek(toOffset: UInt64(start * 2))
        guard let pcm = try handle.read(upToCount: count), pcm.count == count else { throw Failure.unavailable }

        var wav = Data("RIFF".utf8)
        func append<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.littleEndian) { wav.append(contentsOf: $0) }
        }
        append(UInt32(36 + count))
        wav.append(Data("WAVEfmt ".utf8))
        append(UInt32(16))
        append(UInt16(1)) // PCM
        append(UInt16(1)) // моно
        append(UInt32(sampleRate))
        append(UInt32(sampleRate * 2))
        append(UInt16(2))
        append(UInt16(16))
        wav.append(Data("data".utf8))
        append(UInt32(count))
        wav.append(pcm)
        return wav
    }

    /// A mixed clip may be replaced by another excerpt, never by a slice of the same audio.
    @discardableResult
    public static func save(_ answer: VoiceAnswer, for card: VoiceCard) throws -> VoiceCard? {
        try update(card, answer: answer)
    }

    public static func undo(_ card: VoiceCard) throws {
        _ = try update(card, answer: nil)
    }

    private static func update(_ card: VoiceCard, answer: VoiceAnswer?) throws -> VoiceCard? {
        writeLock.lock()
        defer { writeLock.unlock() }
        var snapshot = try Snapshot(card.session, live: card.live)
        let item = try snapshot.current(card, undo: answer == nil)
        if let answer {
            guard !snapshot.decisions.contains(where: { $0.matches(item) }) else { throw Failure.invalidAnswer }
            let verdict: Decision.Verdict
            let confirmed: String?
            switch answer {
            case .correct:
                guard let proposed = card.proposed else { throw Failure.invalidAnswer }
                (verdict, confirmed) = (.correct, proposed)
            case .wrong: (verdict, confirmed) = (.wrong, nil)
            case .skip: (verdict, confirmed) = (.skip, nil)
            case .mixed: (verdict, confirmed) = (.mixed, nil)
            case .named(let raw):
                guard let value = name(raw) else { throw Failure.invalidAnswer }
                (verdict, confirmed) = (.named, value)
            }
            snapshot.decisions.append(Decision(session: card.session.id, start: card.start, end: card.end,
                                               emb: item.emb, suggested: card.proposed, verdict: verdict,
                                               name: confirmed, reviewed_at: ISO8601DateFormatter().string(from: Date())))
        } else {
            guard let index = snapshot.decisions.firstIndex(where: { $0.matches(item) }) else {
                throw Failure.invalidAnswer
            }
            snapshot.decisions.remove(at: index)
        }
        try JSONEncoder().encode(snapshot.decisions).write(to: reviewURL(card.session), options: .atomic)
        guard answer == .mixed else { return nil }
        return snapshot.selected(live: card.live).first { candidate in
            candidate.cluster == item.cluster && !candidate.card.possibleMix &&
            !snapshot.decisions.contains { $0.matches(candidate) }
        }?.card
    }
}

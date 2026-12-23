import Foundation
import CryptoKit

/// One joined room, independent of the browser tab and of any audio capture.
public struct ActiveMeeting: Equatable {
    public let key: String
    public let info: MeetingInfo
    public let people: TalkSnapshot

    // Only accept a participant grid inside the named web document. Other windows,
    // lobby tabs and a missing accessibility tree must not end or replace a meeting.
    public static func observed(tabs: [BrowserTab], hosts: [String], dump: String) -> Self? {
        var document: (depth: Int, title: String, lines: [String])?
        var matches: [Self] = []
        func finish() {
            guard let document, let people = TalkSnapshot.parse(document.lines.joined(separator: "\n")) else { return }
            let candidates = tabs.filter {
                BrowserTabs.isWorkMeeting($0, hosts: hosts) && BrowserTabs.cleanTitle($0.title) == document.title
            }
            let keys = Set(candidates.compactMap { tab -> String? in
                guard let url = URLComponents(string: tab.url), let host = url.host else { return nil }
                return host.lowercased() + "/" + url.percentEncodedPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            })
            guard keys.count == 1, let room = keys.first, !BrowserTabs.isPlaceholder(document.title) else { return }
            let key = SHA256.hash(data: Data(room.utf8)).map { String(format: "%02x", $0) }.joined()
            matches.append(Self(key: key, info: MeetingInfo(title: document.title, participants: people.participants.map(\.name), roomKey: key), people: people))
        }
        for line in dump.components(separatedBy: "\n") {
            let depth = line.prefix { $0 == " " }.count
            let node = line.dropFirst(depth)
            if let current = document, depth <= current.depth || node.hasPrefix("AXWebArea") {
                finish()
                document = nil
            }
            if node.hasPrefix("AXWebArea "), let start = node.range(of: "title='"),
               let end = node[start.upperBound...].firstIndex(of: "'") {
                document = (depth, BrowserTabs.cleanTitle(String(node[start.upperBound..<end])), [])
            } else if document != nil {
                document?.lines.append(line)
            }
        }
        finish()
        return matches.count == 1 ? matches[0] : nil
    }
}

/// When two joined windows coexist, only the arrival of a previously unseen
/// room establishes a switch. A temporary loss of all AX evidence is inconclusive.
public struct JoinedRooms {
    private var previous = Set<String>()
    private var known = Set<String>()
    public private(set) var selected: String?
    public init() {}
    public mutating func update(_ rooms: [ActiveMeeting]) -> ActiveMeeting? {
        let keys = Set(rooms.map(\.key))
        guard !keys.isEmpty else { return nil }
        let added = keys.subtracting(previous)
        previous = keys
        let fresh = added.subtracting(known)
        if fresh.count == 1 {
            selected = fresh.first
        } else if let current = selected, !keys.contains(current), added.count == 1 {
            selected = added.first
        }
        known.formUnion(keys)
        if selected == nil && keys.count == 1 { selected = keys.first }
        return rooms.first { $0.key == selected }
    }
}

extension JoinedRooms {
    /// Проверяем и после одноразового события отпускания микрофона.
    /// Если звонок начался без микрофона, достаточен тот же период отсутствия комнаты.
    public static func resolve(_ event: MeetingEvent?, microphoneApp: String?,
                               lastSeen: Date?, now: Date) -> MeetingEvent? {
        guard microphoneApp == nil, let lastSeen else { return event }
        return now.timeIntervalSince(lastSeen) >= MeetingDetector.defaultEndGrace ? .ended : nil
    }
}

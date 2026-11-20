import Testing
@testable import TranscriberCore

@Test func roomRequiresJoinedDocumentAndSurvivesReopening() {
    let host = "calls.example.org"
    let a = BrowserTab(title: "Workshop", url: "https://calls.example.org/a?join=1")
    let reopened = BrowserTab(title: "Workshop", url: "https://calls.example.org/a")
    let b = BrowserTab(title: "Planning", url: "https://calls.example.org/b")
    let grid = "  AXGroup class='participants'"
    func observed(_ tabs: [BrowserTab], _ dump: String) -> ActiveMeeting? {
        ActiveMeeting.observed(tabs: tabs, hosts: [host], dump: dump)
    }
    let first = "AXWebArea title='Workshop'\n" + grid
    let second = "AXWebArea title='Planning'\n" + grid
    #expect(observed([a], first)?.key != nil)
    #expect(observed([a], first)?.key == observed([reopened], first)?.key)
    #expect(observed([a, b], second)?.info.title == "Planning")
    #expect(observed([a, b], first + "\n" + second) == nil)
    #expect(observed([a], "AXWebArea title='Workshop'") == nil)
    #expect(observed([], first) == nil)
}

@Test func newJoinedRoomWinsEvenIfPreviousWindowRemainsOpen() throws {
    func room(_ id: String) throws -> ActiveMeeting {
        try #require(ActiveMeeting.observed(tabs: [BrowserTab(title: id, url: "https://meet.example.org/" + id)],
            hosts: ["meet.example.org"], dump: "AXWebArea title='" + id + "'\n  AXGroup class='participants'"))
    }
    let a = try room("first")
    let b = try room("second")
    var rooms = JoinedRooms()
    #expect(rooms.update([a]) == a)
    #expect(rooms.update([]) == nil)
    #expect(rooms.update([a]) == a)
    #expect(rooms.update([a, b]) == b)
    #expect(rooms.update([b, a]) == b)
    #expect(rooms.update([a]) == nil)
}

import FeeqdCore
import XCTest

/// `Feeqd.repliesStatus()` and the "The team replied" row: only the team's replies, on the
/// user's own requests, until they open them.
@MainActor
final class ReplyNewsTests: XCTestCase {
    private let board = "b"
    private var defaults: UserDefaults!
    private var marks: ReplyMarks!

    override func setUp() {
        super.setUp()
        StubURLProtocol.reset()
        let suite = "ReplyNewsTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
        defaults.removePersistentDomain(forName: suite)
        marks = ReplyMarks(defaults: defaults)
    }

    private func entry(_ id: String, comments: Int) -> Entry {
        Entry(id: id, boardID: board, title: id, createdAt: Date(timeIntervalSince1970: 1_759_312_800), commentCount: comments)
    }

    /// `comments` per request: (is the team's, created at). The bodies are made here: the
    /// responder runs on the URL loading thread.
    private func route(_ comments: [String: [(Bool, String)]]) {
        var bodies: [String: Data] = [:]
        for (id, list) in comments {
            let items = list.enumerated().map { index, comment in
                #"{"id": "c\#(index)", "content": "hi", "is_team_member": \#(comment.0), "created_at": "\#(comment.1)"}"#
            }
            bodies[id] = Data(#"""
            {"items": [\#(items.joined(separator: ","))],
             "pagination": {"page": 1, "page_size": 100, "total_items": \#(items.count), "total_pages": 1, "has_next": false}}
            """#.utf8)
        }
        let answers = bodies
        StubURLProtocol.responder = { request in
            let path = request.url?.path ?? ""
            guard path.hasPrefix("/sdk/boards/b/mine/"), path.hasSuffix("/comments") else { return .init(status: 404) }
            let id = path.components(separatedBy: "/")[5]
            return .json(200, answers[id] ?? Data(#"{"items": [], "pagination": {"page": 1, "page_size": 100, "total_items": 0, "total_pages": 0, "has_next": false}}"#.utf8))
        }
    }

    private func date(_ iso: String) throws -> Date {
        try XCTUnwrap(ISO8601DateFormatter().date(from: iso))
    }

    func testTheFirstCountTakesWhatIsThereAsSeenAndAsksNothing() async {
        route(["a": [(true, "2026-10-02T10:00:00")]])
        let unread = await ReplyNews.unread(.stubbed(), boardID: board, mine: [entry("a", comments: 1)], marks: marks)
        XCTAssertTrue(unread.isEmpty, "an update must not light up every old reply")
        XCTAssertTrue(StubURLProtocol.requests.isEmpty)
    }

    func testATeamReplyAfterTheVisitIsNew() async throws {
        marks.start(board)
        marks.set(.init(seenAt: try date("2026-10-05T00:00:00Z"), count: 1, hasNew: false), for: "a")
        route(["a": [(false, "2026-10-04T10:00:00"), (true, "2026-10-06T10:00:00")]])

        let unread = await ReplyNews.unread(.stubbed(), boardID: board, mine: [entry("a", comments: 2)], marks: marks)
        XCTAssertEqual(unread, ["a"])
    }

    func testAnotherUsersCommentIsNotNew() async throws {
        marks.start(board)
        marks.set(.init(seenAt: try date("2026-10-05T00:00:00Z"), count: 1, hasNew: false), for: "a")
        route(["a": [(true, "2026-10-04T10:00:00"), (false, "2026-10-06T10:00:00")]])

        let client = FeeqdClient.stubbed()
        let unread = await ReplyNews.unread(client, boardID: board, mine: [entry("a", comments: 2)], marks: marks)
        XCTAssertTrue(unread.isEmpty)
        // Checked once: the same count is not read again.
        let before = StubURLProtocol.requests.count
        _ = await ReplyNews.unread(client, boardID: board, mine: [entry("a", comments: 2)], marks: marks)
        XCTAssertEqual(StubURLProtocol.requests.count, before)
    }

    func testAnUnchangedCountAsksNothing() async throws {
        marks.start(board)
        marks.set(.init(seenAt: try date("2026-10-05T00:00:00Z"), count: 2, hasNew: false), for: "a")
        route([:])
        let unread = await ReplyNews.unread(.stubbed(), boardID: board, mine: [entry("a", comments: 2)], marks: marks)
        XCTAssertTrue(unread.isEmpty)
        XCTAssertTrue(StubURLProtocol.requests.isEmpty)
    }

    func testARequestSentLaterCountsEveryTeamReply() async {
        marks.start(board)
        route(["new": [(true, "2026-10-02T10:00:00")]])
        let unread = await ReplyNews.unread(.stubbed(), boardID: board, mine: [entry("new", comments: 1)], marks: marks)
        XCTAssertEqual(unread, ["new"])
    }

    func testItStaysNewUntilOpened() async throws {
        marks.start(board)
        marks.set(.init(seenAt: try date("2026-10-05T00:00:00Z"), count: 0, hasNew: false), for: "a")
        route(["a": [(true, "2026-10-06T10:00:00")]])
        let client = FeeqdClient.stubbed()
        let first = await ReplyNews.unread(client, boardID: board, mine: [entry("a", comments: 1)], marks: marks)
        XCTAssertEqual(first, ["a"])
        let again = await ReplyNews.unread(client, boardID: board, mine: [entry("a", comments: 1)], marks: marks)
        XCTAssertEqual(again, ["a"], "still new on the next launch")

        // Opened with the device clock behind the server's: the reply still counts as read.
        marks.markSeen("a", count: 1, newest: try date("2026-10-06T10:00:00Z"), now: try date("2026-10-01T00:00:00Z"))
        let after = await ReplyNews.unread(client, boardID: board, mine: [entry("a", comments: 1)], marks: marks)
        XCTAssertTrue(after.isEmpty)
    }

    func testAFailedReadDecidesNothing() async throws {
        marks.start(board)
        marks.set(.init(seenAt: try date("2026-10-05T00:00:00Z"), count: 0, hasNew: false), for: "a")
        StubURLProtocol.responder = { _ in .init(status: 500) }
        let unread = await ReplyNews.unread(.stubbed(), boardID: board, mine: [entry("a", comments: 1)], marks: marks)
        XCTAssertTrue(unread.isEmpty)
        XCTAssertEqual(marks.mark("a")?.count, 0, "read again next time")
    }

    func testItReadsAFewThreadsPerCallAndTheRestNextTime() async throws {
        marks.start(board)
        let ids = (0..<5).map { "e\($0)" }
        for id in ids { marks.set(.init(seenAt: try date("2026-10-05T00:00:00Z"), count: 0, hasNew: false), for: id) }
        route(Dictionary(uniqueKeysWithValues: ids.map { ($0, [(true, "2026-10-06T10:00:00")]) }))
        let client = FeeqdClient.stubbed()
        let mine = ids.map { entry($0, comments: 1) }

        let first = await ReplyNews.unread(client, boardID: board, mine: mine, marks: marks)
        XCTAssertEqual(first.count, ReplyNews.maxReads)
        XCTAssertEqual(StubURLProtocol.requests.count, ReplyNews.maxReads, "the screen needs the rest of the budget")
        let second = await ReplyNews.unread(client, boardID: board, mine: mine, marks: marks)
        XCTAssertEqual(second, Set(ids))
    }

    func testSignOutForgetsEverything() {
        marks.start(board)
        marks.set(.init(seenAt: Date(), count: 1, hasNew: true), for: "a")
        marks.clear()
        XCTAssertNil(marks.mark("a"))
        XCTAssertFalse(marks.isStarted(board))
    }
}

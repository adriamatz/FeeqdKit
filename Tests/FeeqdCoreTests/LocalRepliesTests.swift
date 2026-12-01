import FeeqdCore
import XCTest

/// "The team replied" against a real local stack: the user's own request, a reply from the
/// dashboard, a comment from another user. Skipped unless `FEEQD_REPLIES_KEY` (with the comment
/// scope), `FEEQD_REPLIES_BOARD` and `FEEQD_REPLIES_TEAM_TOKEN` (a dashboard access token of the
/// board's team) are set; `FEEQD_READER_URL` defaults to `http://localhost:8093`.
final class LocalRepliesTests: XCTestCase {
    private func client(_ key: String, device: String) -> FeeqdClient {
        FeeqdClient(
            configuration: ClientConfiguration(
                apiKey: key, readerURL: URL(string: ProcessInfo.processInfo.environment["FEEQD_READER_URL"] ?? "http://localhost:8093")!, gathererURL: URL(string: "http://localhost:8092")!
            ),
            identity: DeviceIdentity(store: InMemorySecretStore([DeviceIdentity.account: device]))
        )
    }

    private func dashboard(_ token: String, _ method: String, _ path: String, body: [String: Any]? = nil) async throws {
        var request = URLRequest(url: URL(string: "http://localhost:8081\(path)")!)
        request.httpMethod = method
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        XCTAssertTrue((200..<300).contains(status), "\(method) \(path): \(status) \(String(decoding: data, as: UTF8.self))")
    }

    /// `/mine` until the request's comment count reaches `count`: the reader may cache.
    private func mine(_ client: FeeqdClient, board: String, entry: String, count: Int) async throws -> [Entry] {
        for _ in 0..<40 {
            let list = try await client.mine(boardID: board)
            if (list.first { $0.id == entry }?.commentCount ?? -1) >= count { return list }
            try await Task.sleep(nanoseconds: 500_000_000)
        }
        XCTFail("comment_count never reached \(count)")
        return try await client.mine(boardID: board)
    }

    func testOnlyTheTeamsRepliesLightItUp() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let key = env["FEEQD_REPLIES_KEY"], let board = env["FEEQD_REPLIES_BOARD"],
              let token = env["FEEQD_REPLIES_TEAM_TOKEN"] else {
            throw XCTSkip("Set the FEEQD_REPLIES_* variables to run against a local stack")
        }
        let suite = "LocalRepliesTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let marks = ReplyMarks(defaults: defaults)
        let author = client(key, device: "qa-author-\(UUID().uuidString.prefix(8))")
        let other = client(key, device: "qa-other-\(UUID().uuidString.prefix(8))")
        // The author sends a request; it waits for the team, in review.
        _ = try await author.submit(boardID: board, title: "Dark mode, QA \(UUID().uuidString.prefix(4))", description: "replies")
        var entry = ""
        for _ in 0..<40 where entry.isEmpty {
            entry = try await author.mine(boardID: board).first?.id ?? ""
            if entry.isEmpty { try await Task.sleep(nanoseconds: 500_000_000) }
        }
        XCTAssertFalse(entry.isEmpty, "the request never arrived")
        let comments = "/api/v1/feedbacks/\(board)/entries/\(entry)/comments"

        // 1. The first count: nothing is new.
        var list = try await author.mine(boardID: board)
        XCTAssertTrue(list.contains { $0.id == entry && $0.onlyYou }, "the request is the author's, in review")
        var unread = await ReplyNews.unread(author, boardID: board, mine: list, marks: marks)
        XCTAssertEqual(unread, [])
        let start = list.first { $0.id == entry }!.commentCount

        // 2. The team replies while it is still in review: new.
        try await Task.sleep(nanoseconds: 1_100_000_000)
        try await dashboard(token, "POST", comments, body: ["content": "Thanks! We are on it."])
        list = try await mine(author, board: board, entry: entry, count: start + 1)
        unread = await ReplyNews.unread(author, boardID: board, mine: list, marks: marks)
        XCTAssertEqual(unread, [entry], "the team's reply is new")
        unread = await ReplyNews.unread(author, boardID: board, mine: list, marks: marks)
        XCTAssertEqual(unread, [entry], "and stays new until opened")

        // 3. Opened: read.
        let thread = try await author.myComments(boardID: board, entryID: entry, page: 1, pageSize: 100).items
        XCTAssertTrue(thread.contains { $0.isTeamMember }, "the author reads the team's reply")
        marks.markSeen(entry, count: list.first { $0.id == entry }!.commentCount, newest: thread.map(\.createdAt).max())
        unread = await ReplyNews.unread(author, boardID: board, mine: list, marks: marks)
        XCTAssertEqual(unread, [])

        // 4. Published, another user comments: nothing new.
        try await dashboard(token, "POST", "/api/v1/feedbacks/\(board)/entries/\(entry)/state", body: ["state": "planned"])
        try await Task.sleep(nanoseconds: 1_100_000_000)
        await other.setClaimedIdentity(id: "qa-other", name: "Another user", email: nil)
        _ = try await other.comment(boardID: board, entryID: entry, content: "Me too")
        list = try await mine(author, board: board, entry: entry, count: start + 2)
        unread = await ReplyNews.unread(author, boardID: board, mine: list, marks: marks)
        XCTAssertEqual(unread, [], "another user's comment never counts")

        // 5. The team replies again: new.
        try await Task.sleep(nanoseconds: 1_100_000_000)
        try await dashboard(token, "POST", comments, body: ["content": "Shipping next week."])
        list = try await mine(author, board: board, entry: entry, count: start + 3)
        unread = await ReplyNews.unread(author, boardID: board, mine: list, marks: marks)
        XCTAssertEqual(unread, [entry])
    }
}

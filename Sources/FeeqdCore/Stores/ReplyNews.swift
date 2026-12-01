import Foundation

/// What this user last saw of each request they sent: when they last opened it, how many
/// comments it had then, and whether a reply from the team has come in since. What
/// `Feeqd.repliesStatus()` and the board's "The team replied" row are made of.
/// UserDefaults is thread-safe, so a copy may cross into the network calls.
package struct ReplyMarks: @unchecked Sendable {
    package static let key = "com.feeqd.feeqdkit.replySeen"
    /// The boards whose requests were already counted once. On a board's first count, what is
    /// there is taken as seen: an update must not light up every old reply at once.
    package static let boardsKey = "com.feeqd.feeqdkit.replyBoards"

    package struct Mark: Equatable {
        /// Team replies after this are new.
        package var seenAt: Date
        /// The comment count the last time it was checked. Only a higher count is read again.
        package var count: Int
        package var hasNew: Bool

        package init(seenAt: Date, count: Int, hasNew: Bool) {
            self.seenAt = seenAt
            self.count = count
            self.hasNew = hasNew
        }
    }

    private let defaults: UserDefaults

    package init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    package func mark(_ entryID: String) -> Mark? {
        guard let raw = defaults.dictionary(forKey: Self.key)?[entryID] as? [String: Any],
              let at = raw["at"] as? Double else { return nil }
        return Mark(
            seenAt: Date(timeIntervalSince1970: at), count: raw["count"] as? Int ?? 0, hasNew: raw["new"] as? Bool ?? false
        )
    }

    package func set(_ mark: Mark, for entryID: String) {
        var all = defaults.dictionary(forKey: Self.key) ?? [:]
        all[entryID] = ["at": mark.seenAt.timeIntervalSince1970, "count": mark.count, "new": mark.hasNew]
        defaults.set(all, forKey: Self.key)
    }

    package func isStarted(_ boardID: String) -> Bool {
        (defaults.stringArray(forKey: Self.boardsKey) ?? []).contains(boardID)
    }

    package func start(_ boardID: String) {
        var boards = defaults.stringArray(forKey: Self.boardsKey) ?? []
        guard !boards.contains(boardID) else { return }
        boards.append(boardID)
        defaults.set(boards, forKey: Self.boardsKey)
    }

    /// The request is on screen: its replies so far are read. The newest comment's time too, for
    /// a device clock behind the server's.
    package func markSeen(_ entryID: String, count: Int, newest: Date?, now: Date = Date()) {
        let at = max(now, newest ?? now, mark(entryID)?.seenAt ?? now)
        set(Mark(seenAt: at, count: count, hasNew: false), for: entryID)
    }

    /// On sign-out: the next person on this install sent none of these.
    package func clear() {
        defaults.removeObject(forKey: Self.key)
        defaults.removeObject(forKey: Self.boardsKey)
    }
}

/// Which of the user's own requests have a reply from the team they have not opened yet.
/// Only the team's: a comment from another user never counts.
package enum ReplyNews {
    /// Comment threads read per call at most. `/mine` and the author's comments share one budget
    /// per device and board (the key's per-device limit, 10 a minute by default), and the screen
    /// needs it too: what is left over is read on the next call.
    package static let maxReads = 3

    /// `mine` is the board's `/mine` answer, which carries each request's comment count. A
    /// request whose count did not grow costs nothing; one that grew is read once, as its author.
    package static func unread(_ client: FeeqdClient, boardID: String, mine: [Entry], marks: ReplyMarks) async -> Set<String> {
        guard marks.isStarted(boardID) else {
            let now = Date()
            for entry in mine where marks.mark(entry.id) == nil {
                marks.set(.init(seenAt: now, count: entry.commentCount, hasNew: false), for: entry.id)
            }
            marks.start(boardID)
            return []
        }
        var unread: Set<String> = []
        var reads = 0
        for entry in mine {
            // Sent after the board was first counted: every team reply on it is new.
            let before = marks.mark(entry.id) ?? .init(seenAt: entry.createdAt, count: 0, hasNew: false)
            var mark = before
            if entry.commentCount > mark.count, reads < maxReads {
                reads += 1
                guard let comments = await comments(client, boardID: boardID, entryID: entry.id) else {
                    if mark.hasNew { unread.insert(entry.id) }
                    continue
                }
                if comments.contains(where: { $0.isTeamMember && $0.createdAt > mark.seenAt }) { mark.hasNew = true }
                mark.count = entry.commentCount
            } else if entry.commentCount < mark.count {
                // A comment was removed: count from here.
                mark.count = entry.commentCount
            }
            // Opened while this was being read: that visit wins.
            if mark != before, marks.mark(entry.id) == nil || marks.mark(entry.id) == before {
                marks.set(mark, for: entry.id)
            }
            if (marks.mark(entry.id) ?? mark).hasNew { unread.insert(entry.id) }
        }
        return unread
    }

    /// As its author (a request still in review reads only there), then the public route on a
    /// backend without the author's one. `nil` when neither answered: nothing is decided.
    private static func comments(_ client: FeeqdClient, boardID: String, entryID: String) async -> [Comment]? {
        do {
            return try await client.myComments(boardID: boardID, entryID: entryID, page: 1, pageSize: 100).items
        } catch {
            guard FeeqdError.wrap(error).isMissingRoute else { return nil }
            return try? await client.comments(boardID: boardID, entryID: entryID, page: 1, pageSize: 100).items
        }
    }
}

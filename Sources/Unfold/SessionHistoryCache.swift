import Foundation

/// Full transcripts remain on disk. Keep a few recent idle chats warm for fast
/// tab switching; displayed and active sessions are outside this cache budget.
@MainActor
enum SessionHistoryCache {
    static func trim(_ sessions: [Session], maximumIdleChats: Int = 8,
                     maximumIdleBytes: Int = 64 * 1024 * 1024, now: Date = Date()) {
        let recentWorkCutoff = now.addingTimeInterval(-3 * 24 * 60 * 60)
        func isRecent(_ session: Session) -> Bool {
            (session.lastConversationActivity ?? session.lastActivity ?? .distantPast) >= recentWorkCutoff
        }
        // Only resident, evictable histories compete for this budget. Avoid
        // repeatedly scanning messages while sorting the whole chat archive.
        var candidates: [(session: Session, recent: Bool)] = []
        for session in sessions {
            session.suspendIdleRuntime(now: now)
            guard session.isHistoryLoaded, session.canReleaseHistory else { continue }
            let recent = isRecent(session)
            // Recent work stays warm. An older chat opened deliberately gets
            // five minutes for quick back-and-forth before returning to disk.
            guard recent || now.timeIntervalSince(session.lastHistoryAccess) < 300 else {
                session.releaseHistory()
                continue
            }
            candidates.append((session, recent))
        }
        candidates.sort {
            if $0.recent != $1.recent { return $0.recent }
            return $0.session.historyAccessOrder > $1.session.historyAccessOrder
        }
        var count = 0
        var bytes = 0
        for (session, _) in candidates {
            guard count < maximumIdleChats else { session.releaseHistory(); continue }
            let cost = session.residentHistoryBytes
            if cost <= maximumIdleBytes - bytes {
                count += 1; bytes += cost
            } else {
                session.releaseHistory()
            }
        }
    }
}

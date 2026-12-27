import Foundation
import GRDB

/// Names one synced thing. `id` is the round's UUID string, the anchor's
/// "<courseId>|<hole>", or `SyncSchema.bagID`.
struct SyncKey: Hashable {
    var kind: SyncKind
    var id: String

    static let bag = SyncKey(kind: .bag, id: SyncSchema.bagID)
    static func round(_ id: UUID) -> SyncKey { SyncKey(kind: .round, id: id.uuidString) }
    static func anchor(courseID: String, holeNumber: Int) -> SyncKey {
        SyncKey(kind: .anchor, id: LocalCourseAnchor.makeID(courseId: courseID, holeNumber: holeNumber))
    }
}

/// What a server stores for one key: opaque JSON plus when it last changed.
struct SyncRecord: Equatable {
    enum Content: Equatable {
        /// `trail` is set for rounds only.
        case document(Data, trail: Data?)
        /// Deletions are records too, so a stale copy can't bring a round back.
        case deleted
    }

    var key: SyncKey
    /// Milliseconds since 1970, UTC.
    var modifiedAt: Int64
    var content: Content
}

/// A record ready to send. Hand `changeCount` back to `markSynced` once the
/// server has it.
struct OutgoingChange: Equatable {
    var record: SyncRecord
    var changeCount: Int64
}

enum SyncOutcome: Equatable {
    /// The local copy now matches the server's.
    case applied
    /// Both sides had something; the result is waiting to be sent.
    case merged
    /// The local copy is newer (or the round is being played right now).
    case keptLocal
    case alreadyCurrent
}

/// The seam between the logbook and whatever carries it to other devices.
/// Nothing here knows about iCloud: a transport sends `pendingKeys()` →
/// `outgoing(_:)`, confirms with `markSynced`, and feeds what it receives to
/// `apply(_:)`. The newer copy of a whole record wins.
///
/// Synchronous GRDB, like the repositories: don't call from an async context
/// (see `CourseDataRepository.allCoursesFromAsyncContext`). After `apply`
/// changes a bag or round, the caller must refresh `ClubCatalog` and
/// `ClubAverages`.
enum SyncStore {
    // MARK: - Sending

    /// Everything with unsent changes, oldest change first. A resumed round
    /// waits until it is ended again.
    static func pendingKeys() throws -> [SyncKey] {
        try Database.shared.read { db in
            try SyncState.fetchAll(db, sql: """
                SELECT * FROM syncState
                WHERE changeCount <> syncedCount
                  AND NOT (kind = 'round' AND EXISTS (
                    SELECT 1 FROM round WHERE round.id = syncState.entityID AND round.endedAt IS NULL))
                ORDER BY modifiedAt, kind
                """).map(\.key)
        }
    }

    /// The record to send for `key`, read in one transaction. nil when there
    /// is nothing to send: unknown key, or a round that is live again.
    static func outgoing(_ key: SyncKey) throws -> OutgoingChange? {
        try Database.shared.read { db in
            guard let state = try SyncState.fetch(db, key) else { return nil }
            let content: SyncRecord.Content
            if state.isDeleted {
                content = .deleted
            } else if let packed = try SyncPacking.pack(db, key) {
                content = packed
            } else {
                return nil
            }
            return OutgoingChange(
                record: SyncRecord(key: key, modifiedAt: state.modifiedAt, content: content),
                changeCount: state.changeCount)
        }
    }

    /// Records that the server has the version with this `changeCount`. Edits
    /// made since then stay pending.
    static func markSynced(_ key: SyncKey, changeCount: Int64) throws {
        try Database.shared.write { db in
            try db.execute(sql: """
                UPDATE syncState SET syncedCount = MAX(syncedCount, MIN(?, changeCount))
                WHERE kind = ? AND entityID = ?
                """, arguments: [changeCount, key.kind.rawValue, key.entityID])
        }
    }

    // MARK: - Receiving

    /// Brings one server record into the logbook, all or nothing. Throws
    /// `SyncError` (or a decoding error) without changing anything.
    @discardableResult
    static func apply(_ record: SyncRecord) throws -> SyncOutcome {
        try Database.shared.write { db in
            let local = try SyncState.fetch(db, record.key)
            if local?.modifiedAt == record.modifiedAt { return .alreadyCurrent }
            switch record.key.kind {
            case .round: return try applyRound(db, record, local: local)
            case .bag: return try applyBag(db, record, local: local)
            case .anchor: return try applyAnchor(db, record, local: local)
            }
        }
    }

    private static func applyRound(_ db: GRDB.Database, _ record: SyncRecord,
                                   local: SyncState?) throws -> SyncOutcome {
        guard let id = UUID(uuidString: record.key.id) else {
            throw SyncError.invalidDocument("round id \(record.key.id)")
        }
        // A round resumed on this phone is being played: ending it gives it a
        // newer timestamp than anything received meanwhile.
        if let round = try Round.fetchOne(db, key: id), round.endedAt == nil { return .keptLocal }
        if let local, local.modifiedAt > record.modifiedAt { return .keptLocal }

        switch record.content {
        case .deleted:
            _ = try Round.deleteOne(db, key: id)
        case let .document(data, trail):
            let document = try SyncCoding.decode(RoundDocument.self, from: data)
            guard document.id == id else { throw SyncError.invalidDocument("round id doesn't match its record") }
            let trailDocument = try trail.map { try SyncCoding.decode(TrailDocument.self, from: $0) }
            // Clubs the round brings along are a side effect of receiving it,
            // not an edit to the bag.
            let bag = try SyncState.fetch(db, .bag)
            try SyncPacking.unpack(db, document, trail: trailDocument)
            try bag?.save(db)
        }
        try settle(db, record)
        return .applied
    }

    private static func applyBag(_ db: GRDB.Database, _ record: SyncRecord,
                                 local: SyncState?) throws -> SyncOutcome {
        guard case let .document(data, _) = record.content else {
            throw SyncError.invalidDocument("the bag can't be deleted")
        }
        // Until this phone's bag has synced once, the server's wins whatever
        // its age: a new phone adopts the golfer's bag, never replaces it.
        if let local, local.hasSynced, local.modifiedAt > record.modifiedAt { return .keptLocal }
        try SyncPacking.unpack(db, SyncCoding.decode(BagDocument.self, from: data))
        try settle(db, record)
        return .applied
    }

    /// Tee and green are captured separately, maybe on different phones, so
    /// the newer copy wins point by point and neither point is lost.
    private static func applyAnchor(_ db: GRDB.Database, _ record: SyncRecord,
                                    local: SyncState?) throws -> SyncOutcome {
        guard case let .document(data, _) = record.content else {
            throw SyncError.invalidDocument("an anchor can't be deleted")
        }
        let document = try SyncCoding.decode(AnchorDocument.self, from: data)
        let incoming = try SyncPacking.anchor(document)
        guard incoming.id == record.key.id else {
            throw SyncError.invalidDocument("anchor id doesn't match its record")
        }
        guard let local, let existing = try LocalCourseAnchor.fetchOne(db, key: incoming.id) else {
            try incoming.save(db)
            try settle(db, record)
            return .applied
        }
        let remoteIsNewer = record.modifiedAt > local.modifiedAt
        let merged = remoteIsNewer ? incoming.filled(from: existing) : existing.filled(from: incoming)
        try merged.save(db)
        if merged.tee == incoming.tee, merged.green == incoming.green {
            try settle(db, record)
            return .applied
        }
        // Newer than both, so every phone ends up with the merged copy.
        var state = local
        state.modifiedAt = max(local.modifiedAt, record.modifiedAt) + 1
        state.changeCount += 1
        try state.save(db)
        return .merged
    }

    /// Marks the local copy as being exactly the server's, overwriting what
    /// the triggers recorded while it was written.
    private static func settle(_ db: GRDB.Database, _ record: SyncRecord) throws {
        let count = max(try SyncState.fetch(db, record.key)?.changeCount ?? 0, 1)
        try SyncState(key: record.key, modifiedAt: record.modifiedAt, isDeleted: record.content == .deleted,
                      changeCount: count, syncedCount: count).save(db)
    }
}

private extension LocalCourseAnchor {
    func filled(from other: LocalCourseAnchor) -> LocalCourseAnchor {
        var result = self
        if tee == nil {
            result.teeLat = other.teeLat
            result.teeLng = other.teeLng
        }
        if green == nil {
            result.greenLat = other.greenLat
            result.greenLng = other.greenLng
        }
        return result
    }
}

// MARK: - syncState rows

/// One `syncState` row. See `SyncSchema` for what the counts mean.
struct SyncState: FetchableRecord, Equatable {
    var key: SyncKey
    var modifiedAt: Int64
    var isDeleted: Bool
    var changeCount: Int64
    var syncedCount: Int64

    var hasSynced: Bool { syncedCount > 0 }

    static func fetch(_ db: GRDB.Database, _ key: SyncKey) throws -> SyncState? {
        try fetchOne(db, sql: "SELECT * FROM syncState WHERE kind = ? AND entityID = ?",
                     arguments: [key.kind.rawValue, key.entityID])
    }

    func save(_ db: GRDB.Database) throws {
        try db.execute(sql: """
            INSERT OR REPLACE INTO syncState (kind, entityID, modifiedAt, isDeleted, changeCount, syncedCount)
            VALUES (?, ?, ?, ?, ?, ?)
            """, arguments: [key.kind.rawValue, key.entityID, modifiedAt, isDeleted, changeCount, syncedCount])
    }
}

extension SyncState {
    init(row: Row) throws {
        let name: String = row["kind"]
        guard let kind = SyncKind(rawValue: name) else { throw SyncError.invalidDocument("sync kind \(name)") }
        let id: String
        if kind == .round {
            let uuid: UUID = row["entityID"]
            id = uuid.uuidString
        } else {
            id = row["entityID"]
        }
        self.init(key: SyncKey(kind: kind, id: id), modifiedAt: row["modifiedAt"], isDeleted: row["isDeleted"],
                  changeCount: row["changeCount"], syncedCount: row["syncedCount"])
    }
}

extension SyncKey {
    /// The key as the synced table stores it: rounds use UUID blobs.
    var entityID: DatabaseValue {
        if kind == .round, let uuid = UUID(uuidString: id) { return uuid.databaseValue }
        return id.databaseValue
    }
}

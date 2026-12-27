import Foundation
import GRDB

/// What syncs, as units. A round travels whole (holes, shots, penalties, trail)
/// because shot edits renumber their neighbours: merging row by row could
/// scramble a hole. The club catalog and bag travel together because active
/// short names must be unique across the whole catalog.
enum SyncKind: String, Codable, CaseIterable {
    case round
    case bag
    case anchor
}

/// The `syncState` table (v12) and the triggers that maintain it.
///
/// `changeCount` goes up on every local write; `syncedCount` is the
/// `changeCount` last known to be on the server. They differ = there is
/// something to send. Counting (rather than a dirty flag) means an edit made
/// while an upload is in flight is never marked as sent.
///
/// `modifiedAt` is integer milliseconds since 1970 (UTC), so "which is newer"
/// is never at the mercy of date-string rounding.
///
/// `entityID` holds the synced row's own key as that table stores it (a UUID
/// blob for rounds, text for the rest), so triggers can copy it verbatim.
enum SyncSchema {
    static let bagID = "bag"

    private static let nowMs = "CAST(ROUND((julianday('now') - 2440587.5) * 86400000) AS INTEGER)"

    static func create(_ db: GRDB.Database) throws {
        try db.create(table: "syncState") { t in
            t.column("kind", .text).notNull()
            t.column("entityID", .blob).notNull()
            t.column("modifiedAt", .integer).notNull()
            t.column("isDeleted", .boolean).notNull().defaults(to: false)
            t.column("changeCount", .integer).notNull()
            t.column("syncedCount", .integer).notNull()
            t.primaryKey(["kind", "entityID"])
        }
        // The course card a received round came with. This phone's catalog may
        // not have the course, and sending the round on must not lose the card.
        try db.create(table: "receivedCourseCard") { t in
            t.column("roundID", .text).primaryKey().references("round", onDelete: .cascade)
            t.column("courseID", .text)
            t.column("holesJSON", .text).notNull()
        }
        try createTriggers(db)
        try seedExistingData(db)
    }

    // MARK: - Triggers

    private static func createTriggers(_ db: GRDB.Database) throws {
        // Rounds. A live round isn't tracked: ending it is what makes it
        // syncable, so a second phone never resumes someone else's live round.
        for event in ["INSERT", "UPDATE"] {
            try trigger(db, event, on: "round", touchRound(id: "NEW.id"))
        }
        try trigger(db, "DELETE", on: "round", """
            INSERT INTO syncState (kind, entityID, modifiedAt, isDeleted, changeCount, syncedCount)
            VALUES ('round', OLD.id, \(nowMs), 1, 1, 0)
            ON CONFLICT (kind, entityID) DO UPDATE SET
              modifiedAt = excluded.modifiedAt, isDeleted = 1, changeCount = changeCount + 1;
            """)

        // A round's children. When the round itself is being deleted these
        // find no round row and do nothing.
        for event in ["INSERT", "UPDATE", "DELETE"] {
            let row = event == "DELETE" ? "OLD" : "NEW"
            for table in ["hole", "tracePoint"] {
                try trigger(db, event, on: table, touchRound(id: "\(row).roundID"))
            }
            for table in ["shot", "penalty"] {
                try trigger(db, event, on: table,
                            touchRound(id: "(SELECT roundID FROM hole WHERE id = \(row).holeID)"))
            }
            for table in ["club", "clubConfiguration"] {
                try trigger(db, event, on: table, touch(.bag, id: "'\(bagID)'"))
            }
        }

        // Anchors are only ever captured or moved, never deleted.
        for event in ["INSERT", "UPDATE"] {
            try trigger(db, event, on: "localCourseAnchor", touch(.anchor, id: "NEW.id"))
        }
    }

    private static func trigger(_ db: GRDB.Database, _ event: String, on table: String, _ body: String) throws {
        try db.execute(sql: """
            CREATE TRIGGER sync_\(table)_\(event.lowercased()) AFTER \(event) ON "\(table)"
            BEGIN
            \(body)
            END
            """)
    }

    private static func touchRound(id: String) -> String {
        touch(.round, id: "id", from: "FROM round WHERE id = \(id) AND endedAt IS NOT NULL")
    }

    /// `WHERE true` keeps SQLite from reading `ON CONFLICT` as a join clause.
    private static func touch(_ kind: SyncKind, id: String, from: String = "WHERE true") -> String {
        """
        INSERT INTO syncState (kind, entityID, modifiedAt, isDeleted, changeCount, syncedCount)
        SELECT '\(kind.rawValue)', \(id), \(nowMs), 0, 1, 0 \(from)
        ON CONFLICT (kind, entityID) DO UPDATE SET
          modifiedAt = excluded.modifiedAt, isDeleted = 0, changeCount = changeCount + 1;
        """
    }

    // MARK: - Data from before sync

    /// Everything already on the phone is waiting to be sent, except a bag
    /// nobody has touched: a fresh install must never look newer than the bag
    /// the golfer set up on their other phone.
    private static func seedExistingData(_ db: GRDB.Database) throws {
        try db.execute(sql: touch(.round, id: "id", from: "FROM round WHERE endedAt IS NOT NULL"))
        try db.execute(sql: touch(.anchor, id: "id", from: "FROM localCourseAnchor WHERE true"))
        if try isUntouchedBag(db) {
            try db.execute(sql: """
                INSERT INTO syncState (kind, entityID, modifiedAt, isDeleted, changeCount, syncedCount)
                VALUES ('bag', '\(bagID)', 0, 0, 0, 0)
                """)
        } else {
            try db.execute(sql: touch(.bag, id: "'\(bagID)'"))
        }
    }

    /// Reads columns by name rather than decoding `Club`, so a later column on
    /// `Club` can't break this migration.
    private static func isUntouchedBag(_ db: GRDB.Database) throws -> Bool {
        guard try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM clubConfiguration") == 0 else { return false }
        let clubs = try Row.fetchAll(db, sql: "SELECT * FROM club ORDER BY sortOrder").map { row -> [String] in
            let yards: Int = row["defaultYards"], order: Int = row["sortOrder"], archived: Bool = row["isArchived"]
            return [row["id"], row["name"], row["shortName"], row["kind"], "\(yards)", "\(order)", "\(archived)"]
        }
        return clubs == Club.seedCatalog.map {
            [$0.id, $0.name, $0.shortName, $0.kind.rawValue, "\($0.defaultYards)", "\($0.sortOrder)", "\($0.isArchived)"]
        }
    }
}

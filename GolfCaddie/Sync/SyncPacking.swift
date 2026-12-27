import CoreLocation
import Foundation
import GRDB

/// Database rows ⇄ sync documents. Callers own the transaction.
enum SyncPacking {
    // MARK: - Rows → documents

    /// nil when the row is gone, or the round is still being played.
    static func pack(_ db: GRDB.Database, _ key: SyncKey) throws -> SyncRecord.Content? {
        switch key.kind {
        case .round:
            guard let id = UUID(uuidString: key.id), let round = try Round.fetchOne(db, key: id),
                  let document = try roundDocument(db, round) else { return nil }
            return try .document(SyncCoding.encode(document), trail: SyncCoding.encode(trailDocument(db, id)))
        case .bag:
            return try .document(SyncCoding.encode(bagDocument(db)), trail: nil)
        case .anchor:
            guard let anchor = try LocalCourseAnchor.fetchOne(db, key: key.id) else { return nil }
            return try .document(SyncCoding.encode(AnchorDocument(anchor)), trail: nil)
        }
    }

    private static func roundDocument(_ db: GRDB.Database, _ round: Round) throws -> RoundDocument? {
        guard let endedAt = round.endedAt else { return nil }
        let holes = try Hole.filter(Column("roundID") == round.id).order(Column("holeNumber")).fetchAll(db)
        let packedHoles = try holes.map { hole in
            // Excluded shots included: another phone can restore them too.
            let shots = try Shot.filter(Column("holeID") == hole.id)
                .order(Column("sequenceNumber"), Column("timestamp")).fetchAll(db)
            let penalties = try Penalty.filter(Column("holeID") == hole.id).order(Column("timestamp")).fetchAll(db)
            return RoundDocument.Hole(hole, shots: shots, penalties: penalties)
        }
        let clubIDs = Set(packedHoles.flatMap(\.shots).compactMap(\.club) + (round.clubsLeftOut ?? []))
        let clubs = try Club.filter(clubIDs.contains(Column("id"))).order(Column("sortOrder")).fetchAll(db)
        return RoundDocument(
            id: round.id, startedAt: round.startedAt, endedAt: endedAt, mode: round.mode,
            startingHole: round.startingHole, notes: round.notes, course: try course(db, round),
            clubs: clubs.map(SyncClub.init), clubsLeftOut: round.clubsLeftOut, holes: packedHoles)
    }

    private static func course(_ db: GRDB.Database, _ round: Round) throws -> RoundDocument.Course? {
        guard round.courseName != nil || round.curatedCourseId != nil else { return nil }
        return try RoundDocument.Course(id: round.curatedCourseId, name: round.courseName,
                                        holes: courseHoles(db, round))
    }

    /// The card the round arrived with, unless it has been linked to another
    /// course since; otherwise the catalog's.
    private static func courseHoles(_ db: GRDB.Database, _ round: Round) throws -> [RoundDocument.CourseHole] {
        let received = try String.fetchOne(
            db, sql: "SELECT holesJSON FROM receivedCourseCard WHERE roundID = ? AND courseID IS ?",
            arguments: [round.id, round.curatedCourseId])
        if let received {
            return try JSONDecoder().decode([RoundDocument.CourseHole].self, from: Data(received.utf8))
        }
        let curated = try round.curatedCourseId.flatMap { try CuratedCourseRecord.fetchOne(db, key: $0)?.decoded() }
        return (curated?.holes ?? []).map {
            .init(number: $0.number, par: $0.par, yards: $0.yards, strokeIndex: $0.strokeIndex)
        }
    }

    private static func keepCourseCard(_ db: GRDB.Database, _ document: RoundDocument) throws {
        try db.execute(sql: "DELETE FROM receivedCourseCard WHERE roundID = ?", arguments: [document.id])
        guard let course = document.course, !course.holes.isEmpty else { return }
        try db.execute(
            sql: "INSERT INTO receivedCourseCard (roundID, courseID, holesJSON) VALUES (?, ?, ?)",
            arguments: [document.id, course.id, String(decoding: try JSONEncoder().encode(course.holes), as: UTF8.self)])
    }

    private static func trailDocument(_ db: GRDB.Database, _ roundID: UUID) throws -> TrailDocument {
        let points = try TracePoint.filter(Column("roundID") == roundID)
            .order(Column("timestamp"), Column("id")).fetchAll(db)
        return TrailDocument(roundID: roundID, points: points.map {
            .init(id: $0.id, timestamp: $0.timestamp, lat: $0.latitude, lng: $0.longitude,
                  accuracy: $0.accuracy, source: $0.source)
        })
    }

    private static func bagDocument(_ db: GRDB.Database) throws -> BagDocument {
        let clubs = try Club.order(Column("sortOrder"), Column("id")).fetchAll(db)
        let json = try String.fetchOne(db, sql: "SELECT bagJSON FROM clubConfiguration WHERE id = 1")
        return BagDocument(clubs: clubs.map(SyncClub.init),
                           bag: try json.map { try JSONDecoder().decode([String].self, from: Data($0.utf8)) })
    }

    // MARK: - Documents → rows

    /// Replaces the round with the document. The round row is updated in
    /// place; its holes (and through them shots and penalties) are rewritten.
    /// No trail = leave the local trail alone.
    static func unpack(_ db: GRDB.Database, _ document: RoundDocument, trail: TrailDocument?) throws {
        try validate(document, trail: trail)
        for club in document.clubs where try !Club.exists(db, key: club.id) {
            // Unknown here: keep the name for the history, out of the bag.
            var archived = Club(club)
            archived.isArchived = true
            try archived.insert(db)
        }
        try Round(document).save(db)
        try keepCourseCard(db, document)
        _ = try Hole.filter(Column("roundID") == document.id).deleteAll(db)
        for hole in document.holes {
            try Hole(hole, roundID: document.id).insert(db)
            for shot in hole.shots { try Shot(shot, holeID: hole.id).insert(db) }
            for penalty in hole.penalties { try Penalty(penalty, holeID: hole.id).insert(db) }
        }
        guard let trail else { return }
        _ = try TracePoint.filter(Column("roundID") == document.id).deleteAll(db)
        for point in trail.points {
            try TracePoint(id: point.id, roundID: document.id, timestamp: point.timestamp, latitude: point.lat,
                           longitude: point.lng, accuracy: point.accuracy, source: point.source).insert(db)
        }
    }

    /// Replaces the club catalog and bag. A local club the document doesn't
    /// have is deleted, or archived if a shot here still uses it.
    static func unpack(_ db: GRDB.Database, _ document: BagDocument) throws {
        let active = document.clubs.filter { !$0.isArchived }
        guard Set(document.clubs.map(\.id)).count == document.clubs.count,
              Set(active.map(\.shortName)).count == active.count else {
            throw SyncError.invalidDocument("duplicate clubs")
        }

        // Archive everything first: only active short names must be unique, so
        // two clubs can trade names without tripping over each other.
        try Club.updateAll(db, Column("isArchived").set(to: true))
        for club in document.clubs { try Club(club).save(db) }
        let ids = document.clubs.map(\.id)
        try Club.filter(!ids.contains(Column("id")))
            .filter(sql: "NOT EXISTS (SELECT 1 FROM shot WHERE shot.club = club.id)")
            .deleteAll(db)

        guard let bag = document.bag else {
            try db.execute(sql: "DELETE FROM clubConfiguration")
            return
        }
        try db.execute(sql: "INSERT OR REPLACE INTO clubConfiguration (id, bagJSON) VALUES (1, ?)",
                       arguments: [String(decoding: try JSONEncoder().encode(bag), as: UTF8.self)])
    }

    static func anchor(_ document: AnchorDocument) throws -> LocalCourseAnchor {
        guard HoleScoring.holeRange.contains(document.holeNumber),
              [document.tee, document.green].allSatisfy({ $0.map { isValid($0.lat, $0.lng) } ?? true }) else {
            throw SyncError.invalidDocument("anchor")
        }
        return LocalCourseAnchor(
            id: LocalCourseAnchor.makeID(courseId: document.courseID, holeNumber: document.holeNumber),
            courseId: document.courseID, holeNumber: document.holeNumber,
            teeLat: document.tee?.lat, teeLng: document.tee?.lng,
            greenLat: document.green?.lat, greenLng: document.green?.lng, capturedAt: document.capturedAt)
    }

    // MARK: - Validation

    /// Refuses only what this app could never have stored itself: a round that
    /// is refused never reaches the other phone.
    private static func validate(_ document: RoundDocument, trail: TrailDocument?) throws {
        guard document.holes.map(\.number).allSatisfy(HoleScoring.holeRange.contains) else {
            throw SyncError.invalidDocument("hole numbers")
        }
        for shot in document.holes.flatMap(\.shots) {
            guard (shot.lat == nil) == (shot.lng == nil), isValid(shot.lat ?? 0, shot.lng ?? 0) else {
                throw SyncError.invalidDocument("shot location")
            }
        }
        guard let trail else { return }
        guard trail.roundID == document.id else { throw SyncError.invalidDocument("trail belongs to another round") }
        guard trail.points.allSatisfy({ isValid($0.lat, $0.lng) }) else {
            throw SyncError.invalidDocument("trail location")
        }
    }

    private static func isValid(_ lat: Double, _ lng: Double) -> Bool {
        CLLocationCoordinate2DIsValid(CLLocationCoordinate2D(latitude: lat, longitude: lng))
    }
}

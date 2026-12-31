import CoreLocation
import Foundation
import GRDB

/// The `club` table (B33) — the data-driven catalog every surface resolves
/// clubs from. Seed rows keep legacy `ClubID` rawValues as ids.
enum ClubRepository {
    /// Active clubs in display order; `includeArchived` adds soft-deleted rows
    /// (needed to render historical shots' club names).
    static func all(includeArchived: Bool = false) throws -> [Club] {
        try Database.shared.read { db in
            var request = Club.order(Column("sortOrder"))
            if !includeArchived {
                request = request.filter(Column("isArchived") == false)
            }
            return try request.fetchAll(db)
        }
    }

    static func club(id: String) throws -> Club? {
        try Database.shared.read { db in try Club.fetchOne(db, key: id) }
    }

    /// Upsert — creation and rename/edit share this. Throws on an active
    /// shortName collision (the partial unique index; the editor validates
    /// first, this is the backstop).
    static func save(_ club: Club) throws {
        try Database.shared.write { db in try club.save(db) }
    }

    /// THE wire resolver: shortName → active club. Watch commands and glasses
    /// POST /api/club funnel through here; archived clubs are off the wire.
    static func from(shortName: String) throws -> Club? {
        try Database.shared.read { db in
            try Club
                .filter(Column("shortName") == shortName)
                .filter(Column("isArchived") == false)
                .fetchOne(db)
        }
    }

    static func isReferencedByShots(id: String) throws -> Bool {
        try Database.shared.read { db in
            try Row.fetchOne(db, sql: "SELECT 1 FROM shot WHERE club = ? LIMIT 1", arguments: [id]) != nil
        }
    }

    /// Delete rule: hard-delete when no shot references the id; otherwise
    /// archive (history keeps its names). Refuses to remove the last active
    /// putter-kind club — the PUTT flows depend on one existing.
    static func delete(id: String) throws {
        try Database.shared.write { db in
            guard let club = try Club.fetchOne(db, key: id) else { return }
            if club.kind == .putter, !club.isArchived {
                let otherPutters = try Club
                    .filter(Column("kind") == ClubKind.putter.rawValue)
                    .filter(Column("isArchived") == false)
                    .filter(Column("id") != id)
                    .fetchCount(db)
                guard otherPutters > 0 else { throw ClubRepositoryError.lastPutter }
            }
            let referenced = try Row.fetchOne(
                db, sql: "SELECT 1 FROM shot WHERE club = ? LIMIT 1", arguments: [id]) != nil
            if referenced {
                var archived = club
                archived.isArchived = true
                try archived.save(db)
            } else {
                try club.delete(db)
            }
        }
    }
}

enum ClubRepositoryError: Error, Equatable {
    /// Deleting/archiving the last active putter-kind club is refused.
    case lastPutter
}

enum ClubConfigurationRepository {
    private static let singletonID: Int64 = 1

    static func load() throws -> ClubConfiguration {
        try Database.shared.read { db in
            let json = try String.fetchOne(
                db,
                sql: "SELECT bagJSON FROM clubConfiguration WHERE id = ?",
                arguments: [singletonID]
            )
            guard let json else { return .empty }
            let bag = try JSONDecoder().decode([String].self, from: Data(json.utf8))
            return ClubConfiguration(bag: bag)
        }
    }

    /// The bag as resolved Club rows, in bag order; drops ids that no longer
    /// resolve (defensive) and archived clubs.
    static func loadBagClubs() throws -> [Club] {
        try load().bag.compactMap { id in
            guard let club = try ClubRepository.club(id: id), !club.isArchived
            else { return nil }
            return club
        }
    }

    static func save(_ config: ClubConfiguration) throws {
        try Database.shared.write { db in
            let data = try JSONEncoder().encode(config.bag)
            let json = String(decoding: data, as: UTF8.self)
            try db.execute(
                sql: """
                INSERT INTO clubConfiguration (id, bagJSON) VALUES (?, ?)
                ON CONFLICT(id) DO UPDATE SET bagJSON = excluded.bagJSON
                """,
                arguments: [singletonID, json]
            )
        }
    }
}

enum RoundRepository {
    static func insert(_ round: Round) throws {
        try Database.shared.write { db in try round.insert(db) }
    }

    static func update(_ round: Round) throws {
        try Database.shared.write { db in try round.update(db) }
    }

    static func activeRound() throws -> Round? {
        try Database.shared.read { db in
            try Round.filter(Column("endedAt") == nil)
                .order(Column("startedAt").desc)
                .fetchOne(db)
        }
    }

    static func allRounds() throws -> [Round] {
        try Database.shared.read { db in
            try Round.order(Column("startedAt").desc).fetchAll(db)
        }
    }

    /// Manually attach a curated course to a round whose `curatedCourseId`
    /// was never resolved (auto-match missed at round start, or the round
    /// predates curated sync). Distinct from the auto path in
    /// `RoundController.resolveCuratedCourse` — that runs once at startRound
    /// and is then frozen on the round; this lets the user retro-link from
    /// the review screen so green-anchor capture can attach. No-op if the
    /// round is gone.
    static func setCuratedCourseId(roundID: UUID, id: String?) throws {
        try Database.shared.write { db in
            guard var r = try Round.filter(Column("id") == roundID).fetchOne(db)
            else { return }
            r.curatedCourseId = id
            try r.update(db)
        }
    }

    /// Delete a round and its dependent rows (holes → shots/penalties,
    /// tracePoint). FK constraints in the schema cascade automatically; this
    /// just removes the round row. Used from the Logbook to discard old or
    /// junk rounds. No-op if the round is already gone.
    static func delete(_ round: Round) throws {
        try Database.shared.write { db in
            _ = try Round.filter(Column("id") == round.id).deleteAll(db)
        }
    }
}

enum HoleRepository {
    static func insert(_ hole: Hole) throws {
        try Database.shared.write { db in try hole.insert(db) }
    }

    static func update(_ hole: Hole) throws {
        try Database.shared.write { db in try hole.update(db) }
    }

    static func holesForRound(_ roundID: UUID) throws -> [Hole] {
        try Database.shared.read { db in
            try Hole.filter(Column("roundID") == roundID)
                .order(Column("holeNumber"))
                .fetchAll(db)
        }
    }

    /// The existing hole row for a (round, holeNumber), or nil if that hole
    /// hasn't been visited yet. Used by flexible hole navigation to return to a
    /// skipped hole without creating a duplicate row.
    static func hole(forRound roundID: UUID, number: Int) throws -> Hole? {
        try Database.shared.read { db in
            try Hole.filter(Column("roundID") == roundID && Column("holeNumber") == number)
                .fetchOne(db)
        }
    }

    static func hole(byID id: UUID) throws -> Hole? {
        try Database.shared.read { db in
            try Hole.filter(Column("id") == id).fetchOne(db)
        }
    }

    /// Sets par on a hole — including an already-confirmed one — WITHOUT
    /// touching `confirmedAt` or creating a next hole. This is the
    /// previous-hole-editor path, deliberately distinct from
    /// `RoundController.confirmHoleAndAdvance` (which is the only place that
    /// also closes the hole + spawns the next one). Score is derived
    /// everywhere (RoundReviewView, GlassesStateMapper), so changing par alone
    /// is sufficient — no recompute. No-op if the hole no longer exists.
    static func setPar(holeID: UUID, par: Int?) throws {
        try Database.shared.write { db in
            guard var hole = try Hole.filter(Column("id") == holeID).fetchOne(db)
            else { return }
            hole.par = par
            try hole.update(db)
        }
    }

    /// The tee shot's finish (nil clears it).
    static func setTeeShot(holeID: UUID, _ teeShot: TeeShotResult?) throws {
        try Database.shared.write { db in
            guard var hole = try Hole.filter(Column("id") == holeID).fetchOne(db)
            else { return }
            hole.teeShot = teeShot
            try hole.update(db)
        }
    }

    /// GIR set by hand (nil = back to worked out from the shots).
    static func setGirOverride(holeID: UUID, _ gir: Bool?) throws {
        try Database.shared.write { db in
            guard var hole = try Hole.filter(Column("id") == holeID).fetchOne(db)
            else { return }
            hole.girOverride = gir
            try hole.update(db)
        }
    }
}

enum PenaltyRepository {
    static func insert(_ penalty: Penalty) throws {
        try Database.shared.write { db in try penalty.insert(db) }
    }

    static func delete(_ penalty: Penalty) throws {
        try Database.shared.write { db in
            _ = try penalty.delete(db)
        }
    }

    /// Changes a penalty as it is stored now: a copy held in memory may name a
    /// shot deleted since. nil when it is gone.
    @discardableResult
    static func modify(_ id: UUID, _ change: (inout Penalty) -> Void) throws -> Penalty? {
        try Database.shared.write { db in
            guard var penalty = try Penalty.fetchOne(db, key: id) else { return nil }
            change(&penalty)
            try penalty.update(db)
            return penalty
        }
    }

    /// Names the shot of each penalty on the hole that goes by its time alone
    /// (logged while playing), before the hole's shots are moved or added to.
    static func nameShots(holeID: UUID, _ db: GRDB.Database) throws {
        let unnamed = try Penalty.filter(Column("holeID") == holeID && Column("afterShotID") == nil).fetchAll(db)
        guard !unnamed.isEmpty else { return }
        let shots = try Shot.filter(Column("holeID") == holeID && Column("excludedAt") == nil)
            .order(Column("sequenceNumber"))
            .fetchAll(db)
        for penalty in unnamed {
            guard let shot = PenaltyPlacement.shot(for: penalty, in: shots) else { continue }
            var named = penalty
            named.afterShotID = shot.id
            try named.update(db)
        }
    }

    static func penaltiesForHole(_ holeID: UUID) throws -> [Penalty] {
        try Database.shared.read { db in
            try Penalty.filter(Column("holeID") == holeID)
                .order(Column("timestamp"))
                .fetchAll(db)
        }
    }
}

enum ShotRepository {
    static func insert(_ shot: Shot) throws {
        try Database.shared.write { db in try shot.insert(db) }
    }

    static func shotsForHole(_ holeID: UUID) throws -> [Shot] {
        try Database.shared.read { db in
            try Shot.filter(Column("holeID") == holeID && Column("excludedAt") == nil)
                .order(Column("sequenceNumber"))
                .fetchAll(db)
        }
    }

    static func count(forHole holeID: UUID) throws -> Int {
        try Database.shared.read { db in
            try Shot.filter(Column("holeID") == holeID && Column("excludedAt") == nil).fetchCount(db)
        }
    }

    /// Strokes reconciliation set aside on this hole (restorable from review).
    static func excludedShotsForHole(_ holeID: UUID) throws -> [Shot] {
        try Database.shared.read { db in
            try Shot.filter(Column("holeID") == holeID && Column("excludedAt") != nil)
                .order(Column("sequenceNumber"))
                .fetchAll(db)
        }
    }

    /// Exclude (`at` set) or restore (`at` nil) strokes. Sequence numbers are
    /// left alone so a restore drops the stroke back where it was.
    static func setExcluded(_ ids: [UUID], at: Date?) throws {
        guard !ids.isEmpty else { return }
        try Database.shared.write { db in
            try Shot.filter(ids.contains(Column("id"))).updateAll(db, Column("excludedAt").set(to: at))
        }
    }

    static func nextSequenceNumber(forHole holeID: UUID) throws -> Int {
        try Database.shared.read { db in
            let maxSeq = try Int.fetchOne(
                db,
                sql: "SELECT MAX(sequenceNumber) FROM shot WHERE holeID = ?",
                arguments: [holeID]
            )
            return (maxSeq ?? 0) + 1
        }
    }

    static func update(_ shot: Shot) throws {
        try Database.shared.write { db in try shot.update(db) }
    }

    static func delete(_ shot: Shot) throws {
        try Database.shared.write { db in
            _ = try shot.delete(db)
        }
    }

    /// Deletes the shot and decrements sequenceNumber on every later shot in
    /// the same hole, atomically.
    static func deleteAndRenumber(_ shot: Shot) throws {
        try Database.shared.write { db in
            // Its penalties stay, after the shot before it.
            let previous = try Shot
                .filter(Column("holeID") == shot.holeID && Column("excludedAt") == nil
                    && Column("sequenceNumber") < shot.sequenceNumber)
                .order(Column("sequenceNumber").desc)
                .fetchOne(db)
            try Penalty.filter(Column("afterShotID") == shot.id)
                .updateAll(db, Column("afterShotID").set(to: previous?.id))
            _ = try shot.delete(db)
            try db.execute(
                sql: """
                UPDATE shot
                SET sequenceNumber = sequenceNumber - 1
                WHERE holeID = ? AND sequenceNumber > ?
                """,
                arguments: [shot.holeID, shot.sequenceNumber]
            )
        }
    }

    /// Refiles a misfiled stroke onto another hole of the same round (e.g. the
    /// phone slipped back a hole and logged swings on the wrong one), in one
    /// write: creates the target hole row if it hasn't been visited, closes the
    /// gap on the source hole like `deleteAndRenumber`, and slots the stroke
    /// into the target hole in timestamp order (before the first stroke logged
    /// after it), shifting later strokes up. Location, club, source and
    /// timestamps are untouched. Excluded strokes keep their slots on both
    /// holes so restore still lands them where they were. Returns the target
    /// hole; a move to the stroke's own hole is a no-op.
    @discardableResult
    static func moveToHole(_ shot: Shot, holeNumber: Int) throws -> Hole {
        try Database.shared.write { db in
            let (source, target) = try moveTarget(for: shot.id, holeNumber: holeNumber, db)
            guard source.id != target.id else { return target }
            try PenaltyRepository.nameShots(holeID: source.id, db)
            try move(shot.id, from: source, to: target, db)
            try Penalty.filter(Column("afterShotID") == shot.id)
                .updateAll(db, Column("holeID").set(to: target.id))
            return target
        }
    }

    /// "From here on it was the next hole": moves a stroke and every later one
    /// on its hole to another hole of the round, in one write. Penalties taken
    /// after that stroke go too. Used when the golfer forgot to finish a hole.
    @discardableResult
    static func moveToHole(from shot: Shot, andLater holeNumber: Int) throws -> Hole {
        try Database.shared.write { db in
            let (source, target) = try moveTarget(for: shot.id, holeNumber: holeNumber, db)
            guard source.id != target.id, let first = try Shot.fetchOne(db, key: shot.id) else { return target }
            try PenaltyRepository.nameShots(holeID: source.id, db)
            let tail = try Shot
                .filter(Column("holeID") == source.id && Column("excludedAt") == nil
                    && Column("sequenceNumber") >= first.sequenceNumber)
                .order(Column("sequenceNumber"))
                .fetchAll(db)
            // Onto an empty hole they keep their order; otherwise each slots in by time.
            let keepOrder = try Shot.filter(Column("holeID") == target.id).isEmpty(db)
            for stroke in tail { try move(stroke.id, from: source, to: target, appending: keepOrder, db) }
            try Penalty
                .filter(Column("holeID") == source.id
                    && (tail.map(\.id).contains(Column("afterShotID"))
                        || (Column("afterShotID") == nil && Column("timestamp") >= first.timestamp)))
                .updateAll(db, Column("holeID").set(to: target.id))
            return target
        }
    }

    /// The stroke's hole and the hole it is going to (created if it hasn't been
    /// visited). A hole marked not played was played after all, and a hole
    /// filled in after the round ended counts as finished.
    private static func moveTarget(for shotID: UUID, holeNumber: Int,
                                   _ db: GRDB.Database) throws -> (source: Hole, target: Hole) {
        guard let shot = try Shot.fetchOne(db, key: shotID),
              let source = try Hole.fetchOne(db, key: shot.holeID)
        else { throw ShotRepositoryError.shotNotFound }
        if source.holeNumber == holeNumber { return (source, source) }
        let roundEnded = try Round.fetchOne(db, key: source.roundID)?.endedAt
        guard var target = try Hole
            .filter(Column("roundID") == source.roundID && Column("holeNumber") == holeNumber)
            .fetchOne(db)
        else {
            let created = Hole(id: UUID(), roundID: source.roundID, holeNumber: holeNumber,
                               par: nil, confirmedAt: roundEnded)
            try created.insert(db)
            return (source, created)
        }
        let before = target
        if target.isNotPlayed { target.scoreSource = nil }
        if target.confirmedAt == nil { target.confirmedAt = roundEnded }
        if target != before { try target.update(db) }
        return (source, target)
    }

    private static func move(_ shotID: UUID, from source: Hole, to target: Hole,
                             appending: Bool = false, _ db: GRDB.Database) throws {
        guard var moved = try Shot.fetchOne(db, key: shotID) else { throw ShotRepositoryError.shotNotFound }
        try db.execute(
            sql: """
            UPDATE shot
            SET sequenceNumber = sequenceNumber - 1
            WHERE holeID = ? AND sequenceNumber > ?
            """,
            arguments: [source.id, moved.sequenceNumber]
        )

        let targetShots = try Shot.filter(Column("holeID") == target.id)
            .order(Column("sequenceNumber"))
            .fetchAll(db)
        let end = (targetShots.last?.sequenceNumber ?? 0) + 1
        let position = appending ? end
            : targetShots.first { $0.timestamp > moved.timestamp }?.sequenceNumber ?? end
        try db.execute(
            sql: """
            UPDATE shot
            SET sequenceNumber = sequenceNumber + 1
            WHERE holeID = ? AND sequenceNumber >= ?
            """,
            arguments: [target.id, position]
        )

        moved.holeID = target.id
        moved.sequenceNumber = position
        try moved.update(db)
    }

    static func shotsForRound(_ roundID: UUID) throws -> [Shot] {
        try Database.shared.read { db in
            try Shot.fetchAll(
                db,
                sql: """
                SELECT s.* FROM shot s
                JOIN hole h ON s.holeID = h.id
                WHERE h.roundID = ? AND s.excludedAt IS NULL
                ORDER BY h.holeNumber, s.sequenceNumber
                """,
                arguments: [roundID]
            )
        }
    }

    /// Inserts a shot at a specific sequence position, shifting any existing
    /// shots at or after that position up by one.
    static func insertShot(_ shot: Shot, at position: Int) throws {
        try Database.shared.write { db in
            try db.execute(
                sql: """
                UPDATE shot
                SET sequenceNumber = sequenceNumber + 1
                WHERE holeID = ? AND sequenceNumber >= ?
                """,
                arguments: [shot.holeID, position]
            )
            var newShot = shot
            newShot.sequenceNumber = position
            try newShot.insert(db)
        }
    }
}

enum ShotRepositoryError: Error, Equatable {
    /// The stroke (or its hole) was deleted before the edit landed.
    case shotNotFound
}

enum CourseDataRepository {
    /// Replace the whole cached catalog with the synced file's courses (the
    /// published file is the full truth, so removed courses get pruned).
    /// Skipped entirely if a course fails to encode — never corrupts the
    /// cache. Atomic.
    static func replaceAll(with courses: [CuratedCourse], fetchedAt: Date) throws {
        let records = courses.compactMap { CuratedCourseRecord.from($0, fetchedAt: fetchedAt) }
        try Database.shared.write { db in
            try CuratedCourseRecord.deleteAll(db)
            for r in records { try r.insert(db) }
        }
    }

    static func course(byId id: String) throws -> CuratedCourse? {
        try Database.shared.read { db in
            try CuratedCourseRecord.filter(Column("id") == id).fetchOne(db)?.decoded()
        }
    }

    static func allCourses() throws -> [CuratedCourse] {
        try Database.shared.read { db in
            try CuratedCourseRecord.fetchAll(db).compactMap { $0.decoded() }
        }
    }

    /// Async-safe wrapper for `allCourses()`. GRDB's synchronous `read` traps
    /// (`unsafeForcedSync called from Swift Concurrent context`) when called
    /// from a `.task`/`.refreshable` closure — see the `.onAppear` note in
    /// ActiveRoundView. `MainActor.run` does NOT fix it (still inside a Task);
    /// hopping through a plain GCD main-queue block exits the cooperative pool
    /// so the sync read is legal. Soft-fails to [] like every call site does.
    static func allCoursesFromAsyncContext() async -> [CuratedCourse] {
        await withCheckedContinuation { cont in
            DispatchQueue.main.async {
                cont.resume(returning: (try? allCourses()) ?? [])
            }
        }
    }

    /// Nearest cached course whose centroid is within `within` metres of the
    /// coordinate, or nil. Tiny dataset → in-Swift haversine is fine.
    static func nearest(
        to coord: CLLocationCoordinate2D,
        within: CLLocationDistance
    ) throws -> CuratedCourse? {
        let origin = CLLocation(latitude: coord.latitude, longitude: coord.longitude)
        let rows = try Database.shared.read { db in try CuratedCourseRecord.fetchAll(db) }
        let scored = rows
            .map { (row: $0, d: CLLocation(latitude: $0.lat, longitude: $0.lng).distance(from: origin)) }
            .filter { $0.d <= within }
            .min { $0.d < $1.d }
        return scored?.row.decoded()
    }

    /// Case-insensitive match of a detected course name against a cached
    /// course's name or aliases — the tiebreak/fallback for proximity.
    static func matching(name: String) throws -> CuratedCourse? {
        let needle = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return nil }
        return try allCourses().first { course in
            if course.name.lowercased() == needle { return true }
            return course.aliases.contains { $0.lowercased() == needle }
        }
    }

    static func loadSyncMeta() throws -> CuratedSyncMeta {
        try Database.shared.read { db in
            try CuratedSyncMeta.fetchOne(db) ?? CuratedSyncMeta()
        }
    }

    static func saveSyncMeta(_ meta: CuratedSyncMeta) throws {
        try Database.shared.write { db in
            var m = meta
            m.id = 1
            try m.save(db)
        }
    }
}

enum LocalAnchorRepository {
    static func anchor(courseId: String, holeNumber: Int) throws -> LocalCourseAnchor? {
        let id = LocalCourseAnchor.makeID(courseId: courseId, holeNumber: holeNumber)
        return try Database.shared.read { db in
            try LocalCourseAnchor.filter(Column("id") == id).fetchOne(db)
        }
    }

    static func anchorsForCourse(_ courseId: String) throws -> [LocalCourseAnchor] {
        try Database.shared.read { db in
            try LocalCourseAnchor.filter(Column("courseId") == courseId)
                .order(Column("holeNumber"))
                .fetchAll(db)
        }
    }

    /// Upsert one anchor point (tee OR green) for a (course, hole) without
    /// clobbering the other — read-modify-write on the deterministic id.
    static func setPoint(
        courseId: String,
        holeNumber: Int,
        which: AnchorKind,
        point: GeoPoint
    ) throws {
        let id = LocalCourseAnchor.makeID(courseId: courseId, holeNumber: holeNumber)
        try Database.shared.write { db in
            var a = try LocalCourseAnchor.filter(Column("id") == id).fetchOne(db)
                ?? LocalCourseAnchor(
                    id: id,
                    courseId: courseId,
                    holeNumber: holeNumber,
                    teeLat: nil, teeLng: nil,
                    greenLat: nil, greenLng: nil,
                    capturedAt: Date()
                )
            switch which {
            case .tee:
                a.teeLat = point.lat
                a.teeLng = point.lng
            case .green:
                a.greenLat = point.lat
                a.greenLng = point.lng
            }
            a.capturedAt = Date()
            try a.save(db)
        }
    }

    enum AnchorKind { case tee, green }
}

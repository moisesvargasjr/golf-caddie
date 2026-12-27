import Foundation
import GRDB
import XCTest
@testable import GolfCaddie

/// Change tracking and conflict rules, played out between two phones (two
/// in-memory databases) that exchange `SyncRecord`s directly.
@MainActor
final class SyncStoreTests: XCTestCase {
    private var phoneA: DatabaseQueue!
    private var phoneB: DatabaseQueue!

    override func setUpWithError() throws {
        phoneA = try TestDatabase.makeInMemory()
        phoneB = try TestDatabase.makeInMemory()
        TestDatabase.install(phoneA)
    }

    override func tearDownWithError() throws { TestDatabase.restore() }

    // MARK: - What gets tracked

    func test_freshInstall_hasNothingToSend() throws {
        XCTAssertEqual(try SyncStore.pendingKeys(), [])
    }

    func test_liveRound_isNotPendingUntilItEnds() throws {
        var round = try TestDatabase.seedRound()
        let hole = try TestDatabase.seedHole(roundID: round.id, holeNumber: 1)
        try TestDatabase.seedShot(holeID: hole.id, sequence: 1)
        XCTAssertEqual(try SyncStore.pendingKeys(), [])
        round.endedAt = Date()
        try RoundRepository.update(round)
        XCTAssertEqual(try SyncStore.pendingKeys(), [.round(round.id)])
    }

    func test_everyKindOfEditToASyncedRound_makesItPending() throws {
        let round = try seedFinishedRound()
        let hole = try XCTUnwrap(try HoleRepository.holesForRound(round.id).first)
        let shot = try XCTUnwrap(try ShotRepository.shotsForHole(hole.id).first)
        let penalty = try XCTUnwrap(try PenaltyRepository.penaltiesForHole(hole.id).first)
        let edits: [(String, () throws -> Void)] = [
            ("par", { try HoleRepository.setPar(holeID: hole.id, par: 5) }),
            ("exclude", { try ShotRepository.setExcluded([shot.id], at: Date()) }),
            ("shot delete", { try ShotRepository.deleteAndRenumber(shot) }),
            ("penalty delete", { try PenaltyRepository.delete(penalty) }),
            ("trail", { try TracePointRepository.insert(self.point(round.id, 99)) }),
            ("course", { try RoundRepository.setCuratedCourseId(roundID: round.id, id: "x") }),
        ]
        for (name, edit) in edits {
            try sendAll()
            XCTAssertEqual(try SyncStore.pendingKeys(), [], name)
            try edit()
            XCTAssertEqual(try SyncStore.pendingKeys(), [.round(round.id)], name)
        }
    }

    func test_editDuringUpload_staysPending() throws {
        let round = try seedFinishedRound()
        let change = try XCTUnwrap(try SyncStore.outgoing(.round(round.id)))
        let hole = try XCTUnwrap(try HoleRepository.holesForRound(round.id).first)
        try HoleRepository.setPar(holeID: hole.id, par: 3)
        try SyncStore.markSynced(.round(round.id), changeCount: change.changeCount)
        XCTAssertEqual(try SyncStore.pendingKeys(), [.round(round.id)])
    }

    // MARK: - Rounds

    func test_round_arrivesComplete_andIsNotSentBack() throws {
        let round = try seedFinishedRound()
        let sent = try XCTUnwrap(try SyncStore.outgoing(.round(round.id)))
        try on(phoneB) {
            XCTAssertEqual(try SyncStore.apply(sent.record), .applied)
            XCTAssertEqual(try SyncStore.pendingKeys(), [])
            XCTAssertEqual(try SyncStore.outgoing(.round(round.id))?.record, sent.record, "byte-identical repack")
            XCTAssertEqual(try SyncStore.apply(sent.record), .alreadyCurrent)
        }
    }

    func test_courseCard_survivesAPhoneWithoutTheCourse_untilRelinked() throws {
        let round = try seedFinishedRound()
        let sent = try record(.round(round.id))
        try on(phoneB) {
            try SyncStore.apply(sent)
            XCTAssertEqual(try packedCourse(round.id)?.holes.map(\.par), [4])
            try RoundRepository.setCuratedCourseId(roundID: round.id, id: "other")
            XCTAssertEqual(try packedCourse(round.id)?.holes.count, 0, "another course's card would be wrong")
        }
    }

    func test_newerEditWins_inBothDirections() throws {
        let round = try seedFinishedRound()
        let original = try record(.round(round.id))
        try on(phoneB) {
            try SyncStore.apply(original)
            let hole = try XCTUnwrap(try HoleRepository.holesForRound(round.id).first)
            try HoleRepository.setPar(holeID: hole.id, par: 5)
            try setModified(.round(round.id), original.modifiedAt + 1000)
            XCTAssertEqual(try SyncStore.apply(older(original, by: -1)), .keptLocal)
            XCTAssertEqual(try HoleRepository.holesForRound(round.id).first?.par, 5)
        }
        let edited = try on(phoneB) { try record(.round(round.id)) }
        XCTAssertEqual(try SyncStore.apply(edited), .applied)
        XCTAssertEqual(try HoleRepository.holesForRound(round.id).first?.par, 5)
        XCTAssertEqual(try record(.round(round.id)), edited)
    }

    func test_deletedRound_isDeletedElsewhere_andStaleCopyCannotReviveIt() throws {
        let round = try seedFinishedRound()
        let copy = try record(.round(round.id))
        try on(phoneB) { try SyncStore.apply(copy) }
        try setModified(.round(round.id), copy.modifiedAt)
        try RoundRepository.delete(round)
        try setModified(.round(round.id), copy.modifiedAt + 1000)
        let deletion = try record(.round(round.id))
        XCTAssertEqual(deletion.content, .deleted)
        try on(phoneB) {
            XCTAssertEqual(try SyncStore.apply(deletion), .applied)
            XCTAssertEqual(try RoundRepository.allRounds(), [])
            XCTAssertEqual(try TracePointRepository.count(forRound: round.id), 0)
            XCTAssertEqual(try SyncStore.pendingKeys(), [])
            XCTAssertEqual(try SyncStore.apply(copy), .keptLocal)
            XCTAssertEqual(try RoundRepository.allRounds(), [])
        }
    }

    func test_resumedRound_ignoresIncomingCopies() throws {
        var round = try seedFinishedRound()
        try sendAll()
        let copy = try record(.round(round.id))
        round.endedAt = nil
        try RoundRepository.update(round)
        XCTAssertNil(try SyncStore.outgoing(.round(round.id)))
        XCTAssertEqual(try SyncStore.apply(older(copy, by: -5000)), .keptLocal)
        XCTAssertNil(try RoundRepository.round(id: round.id)?.endedAt)
    }

    func test_round_bringsItsUnknownClubs_archived_withoutTouchingTheBag() throws {
        try ClubRepository.save(Club(id: "custom", name: "Chipper", shortName: "Ch", kind: .wedge,
                                     defaultYards: 30, sortOrder: 30))
        let round = try seedFinishedRound(club: "custom")
        let sent = try record(.round(round.id))
        try on(phoneB) {
            try SyncStore.apply(sent)
            let club = try XCTUnwrap(try ClubRepository.club(id: "custom"))
            XCTAssertEqual(club.name, "Chipper")
            XCTAssertTrue(club.isArchived)
            XCTAssertEqual(try SyncStore.pendingKeys(), [])
        }
    }

    // MARK: - Bag

    func test_newPhone_adoptsTheBag_evenAfterSettingUpItsOwn() throws {
        try TestDatabase.seedBag(["driver", "putter"])
        let bag = try record(.bag)
        try on(phoneB) {
            try TestDatabase.seedBag(["lobWedge", "putter"])
            try setModified(.bag, bag.modifiedAt + 60000)
            XCTAssertEqual(try SyncStore.apply(bag), .applied)
            XCTAssertEqual(try ClubConfigurationRepository.load().bag, ["driver", "putter"])
            // From now on, newer wins.
            try TestDatabase.seedBag(["driver", "sandWedge", "putter"])
            try setModified(.bag, bag.modifiedAt + 60000)
            XCTAssertEqual(try SyncStore.apply(older(bag, by: -1)), .keptLocal)
        }
    }

    func test_bag_swappedShortNames_andRemovedClubs() throws {
        var driver = try XCTUnwrap(try ClubRepository.club(id: "driver"))
        var wood = try XCTUnwrap(try ClubRepository.club(id: "threeWood"))
        (driver.shortName, wood.shortName) = ("tmp", driver.shortName)
        try ClubRepository.save(driver)
        try ClubRepository.save(wood)
        driver.shortName = "3W"
        try ClubRepository.save(driver)
        try ClubRepository.delete(id: "threeIron")
        try ClubRepository.delete(id: "fourIron")
        let bag = try record(.bag)
        try on(phoneB) {
            _ = try seedFinishedRound(club: "fourIron")
            XCTAssertEqual(try SyncStore.apply(bag), .applied)
            XCTAssertEqual(try ClubRepository.from(shortName: "3W")?.id, "driver")
            XCTAssertEqual(try ClubRepository.from(shortName: "Dr")?.id, "threeWood")
            XCTAssertNil(try ClubRepository.club(id: "threeIron"))
            XCTAssertEqual(try ClubRepository.club(id: "fourIron")?.isArchived, true, "still used by a shot here")
        }
    }

    // MARK: - Anchors

    func test_anchor_teeAndGreenFromDifferentPhones_bothSurviveEverywhere() throws {
        let key = SyncKey.anchor(courseID: "c", holeNumber: 4)
        let tee = GeoPoint(lat: 32.1, lng: -117.1), green = GeoPoint(lat: 32.2, lng: -117.2)
        try TestDatabase.seedLocalAnchor(courseId: "c", holeNumber: 4, tee: tee)
        try setModified(key, 1000)
        let fromA = try record(key)
        let merged = try on(phoneB) {
            try TestDatabase.seedLocalAnchor(courseId: "c", holeNumber: 4, green: green)
            try setModified(key, 2000)
            XCTAssertEqual(try SyncStore.apply(fromA), .merged)
            XCTAssertEqual(try SyncStore.pendingKeys(), [key])
            return try record(key)
        }
        XCTAssertEqual(try SyncStore.apply(merged), .applied)
        let anchor = try XCTUnwrap(try LocalAnchorRepository.anchor(courseId: "c", holeNumber: 4))
        XCTAssertEqual(anchor.tee, tee)
        XCTAssertEqual(anchor.green, green)
        XCTAssertEqual(try SyncStore.pendingKeys(), [])
    }

    // MARK: - Bad input changes nothing

    func test_newerOrInvalidDocuments_throwAndLeaveTheLogbookAlone() throws {
        let round = try seedFinishedRound()
        let good = try record(.round(round.id))
        guard case let .document(data, trail) = good.content else { return XCTFail("no document") }
        let json = String(decoding: data, as: UTF8.self)
        func altered(_ from: String, _ to: String) -> SyncRecord {
            XCTAssertTrue(json.contains(from), from)
            let text = json.replacingOccurrences(of: from, with: to)
            return SyncRecord(key: good.key, modifiedAt: good.modifiedAt, content: .document(Data(text.utf8), trail: trail))
        }
        try on(phoneB) {
            XCTAssertThrowsError(try SyncStore.apply(altered("\"formatVersion\":1", "\"formatVersion\":2"))) {
                XCTAssertEqual($0 as? SyncError, .unsupportedVersion(format: "golfcaddie.round", version: 2))
            }
            XCTAssertThrowsError(try SyncStore.apply(altered("\"number\":7", "\"number\":19")))
            XCTAssertThrowsError(try SyncStore.apply(altered("\"lat\":32.5", "\"lat\":132.5")))
            XCTAssertThrowsError(try SyncStore.apply(altered(round.id.uuidString, UUID().uuidString)))
            XCTAssertEqual(try RoundRepository.allRounds(), [])
            XCTAssertEqual(try SyncStore.pendingKeys(), [])
        }
    }

    // MARK: - Migration

    func test_v12_queuesExistingData_butNotALiveRound() throws {
        let q = try TestDatabase.makeInMemory(upTo: "v11_hole_fir_gir")
        let ended = UUID(), live = UUID()
        try q.write { db in
            try db.execute(sql: "INSERT INTO round (id, startedAt, endedAt) VALUES (?, ?, ?)",
                           arguments: [ended, Date(), Date()])
            try db.execute(sql: "INSERT INTO round (id, startedAt) VALUES (?, ?)", arguments: [live, Date()])
            try db.execute(sql: "UPDATE club SET name = 'Big Stick' WHERE id = 'driver'")
        }
        try Database.migrator.migrate(q)
        try on(q) { XCTAssertEqual(Set(try SyncStore.pendingKeys()), [.round(ended), .bag]) }
    }

    // MARK: - Helpers

    @discardableResult
    private func on<T>(_ queue: DatabaseQueue, _ body: () throws -> T) throws -> T {
        Database.queue = queue
        defer { Database.queue = phoneA }
        return try body()
    }

    private func record(_ key: SyncKey) throws -> SyncRecord {
        try XCTUnwrap(try SyncStore.outgoing(key)).record
    }

    private func packedCourse(_ id: UUID) throws -> RoundDocument.Course? {
        guard case let .document(data, _) = try record(.round(id)).content else { return nil }
        return try SyncCoding.decode(RoundDocument.self, from: data).course
    }

    private func sendAll() throws {
        for key in try SyncStore.pendingKeys() {
            try SyncStore.markSynced(key, changeCount: try XCTUnwrap(try SyncStore.outgoing(key)).changeCount)
        }
    }

    /// The same record, `ms` older (negative = newer).
    private func older(_ record: SyncRecord, by ms: Int64) -> SyncRecord {
        SyncRecord(key: record.key, modifiedAt: record.modifiedAt - ms, content: record.content)
    }

    /// Stands in for the passage of time between edits.
    private func setModified(_ key: SyncKey, _ ms: Int64) throws {
        try Database.shared.write { db in
            var state = try XCTUnwrap(try SyncState.fetch(db, key))
            state.modifiedAt = ms
            try state.save(db)
        }
    }

    private func point(_ roundID: UUID, _ i: Int) -> TracePoint {
        TracePoint(id: UUID(), roundID: roundID, timestamp: Date().addingTimeInterval(Double(i) * 1.377),
                   latitude: 32.5 + Double(i) * 0.0001, longitude: -117.1, accuracy: 4.5,
                   source: i.isMultiple(of: 2) ? .watch : nil)
    }

    /// Every optional column filled somewhere, and odd fractions of a second.
    private func seedFinishedRound(club: String = "driver") throws -> Round {
        let start = Date().addingTimeInterval(-9000.123)
        let round = Round(id: UUID(), startedAt: start, endedAt: Date(), courseName: "Test", notes: "windy / \"cold\"",
                          curatedCourseId: "test", clubsLeftOut: ["lobWedge"], mode: .tracking, startingHole: 7)
        try TestDatabase.seedCuratedCourse(id: "test", holes: [CuratedHole(number: 7, par: 4, yards: 401.5)])
        try RoundRepository.insert(round)
        let hole = Hole(id: UUID(), roundID: round.id, holeNumber: 7, par: 4, confirmedAt: Date(),
                        teeShot: .fairway, girOverride: true)
        try HoleRepository.insert(hole)
        try HoleRepository.setHandScore(roundID: round.id, holeNumber: 8, strokes: 5, putts: 2)
        for i in 1...5 {
            let shot = Shot(id: UUID(), holeID: hole.id, sequenceNumber: i,
                            timestamp: start.addingTimeInterval(Double(i) * 61.0317), latitude: 32.5,
                            longitude: -117.123456789, gpsAccuracy: 3.2, hadGPS: true, club: club, source: .watchAuto,
                            notes: nil, confidence: 0.4, excludedAt: i == 5 ? Date() : nil, locationSource: .watch,
                            locationDisagreementMeters: 12.25)
            try ShotRepository.insert(shot)
        }
        try TestDatabase.seedPenalty(holeID: hole.id, type: .wrongBall, strokeCount: 2)
        for i in 0..<50 { try TracePointRepository.insert(point(round.id, i)) }
        return round
    }
}

final class SyncCodingTests: XCTestCase {
    func test_datesSurviveRepeatedRoundTrips() throws {
        for ms in stride(from: 1_798_308_000_000, to: 1_798_308_003_000, by: 7) {
            let text = SyncCoding.string(from: Date(timeIntervalSince1970: Double(ms) / 1000))
            let again = SyncCoding.string(from: try XCTUnwrap(SyncCoding.date(from: text)))
            XCTAssertEqual(text, again)
            XCTAssertTrue(text.hasSuffix(String(format: ".%03dZ", ms % 1000)), text)
        }
        XCTAssertEqual(SyncCoding.string(from: Date(timeIntervalSince1970: 0)), "1970-01-01T00:00:00.000Z")
        XCTAssertEqual(SyncCoding.date(from: "1970-01-01T00:00:01Z"), Date(timeIntervalSince1970: 1))
        XCTAssertNil(SyncCoding.date(from: "yesterday"))
    }
}
